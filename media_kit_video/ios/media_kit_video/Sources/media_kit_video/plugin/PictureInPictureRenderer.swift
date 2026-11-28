import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import UIKit

#if SWIFT_PACKAGE
  import Mpv
#endif

/// 把 mpv 已渲染的同一像素帧送入系统 PiP，不创建第二个播放器或网络请求。
@available(iOS 15.0, *)
final class PictureInPictureRenderer: NSObject,
  AVPictureInPictureSampleBufferPlaybackDelegate,
  AVPictureInPictureControllerDelegate
{
  private var handle: OpaquePointer?
  private let handleLock = NSLock()
  private let stateCallback: (String, [String: Any]?) -> Void
  private let presentationOwnershipCallback: (Bool) -> Void
  private let renderBoundaryCallback: () -> UInt64
  private let postDiscontinuityFrameCallback: () -> Void
  private let displayLayer = AVSampleBufferDisplayLayer()
  private let captureLock = NSLock()
  private let presentationLock = NSLock()
  private let mediaDataQueue = DispatchQueue(
    label: "com.alexmercerind.media_kit_video.pip.samples"
  )
  private var playbackTimebase: CMTimebase?
  private var stateObserver: PictureInPictureStateObserver?
  private var stateObserverEpoch: UInt64 = 0
  private var timingPolicy = PictureInPictureTimingPolicy()
  private var pictureInPicturePossibleObservation: NSKeyValueObservation?
  private weak var hostLayer: CALayer?
  private var capturePolicy = PictureInPictureCapturePolicy()
  private var lifecycleObservers: [NSObjectProtocol] = []
  private var stoppingExplicitly = false
  private let frameGate = PictureInPictureFrameGate()
  private var renderBoundary = PictureInPictureRenderBoundary()
  private var nativeSeek = PictureInPictureNativeSeekTracker()
  private var awaitingRestartReplay = false
  private var pendingSample: PendingSample?
  private var readinessRequestActive = false
  private var startRequested = false
  private var requestGeneration = 0
  private var cachedPosition = 0.0
  private var cachedDuration = 0.0
  private var cachedPaused = false
  private var cachedBuffering = false
  private var cachedCoreIdle = false
  private var cachedSeeking = false
  private var cachedSpeed = 1.0
  private var presentationOwned = false
  private var cachedFormatDescription: CMVideoFormatDescription?
  private struct PendingSample {
    let sample: CMSampleBuffer
    let snapshot: PictureInPictureTimingPolicy.Snapshot
    let generation: UInt64
    let renderSerial: UInt64
  }
  private struct PresentedFrame {
    let position: Double
    let renderSerial: UInt64
  }
  private var lastPresentedFrame: PresentedFrame?
  /// 上次告诉系统的暂停状态（presentationLock 保护）。
  private var lastNotifiedPaused: Bool?
  /// 上次告诉系统的时长（可播放范围）；nil 为未知（presentationLock 保护）。
  private var lastNotifiedDuration: Double?
  /// iOS 原生直出时的输出目标：mpv 直接把帧送进 [displayLayer]（准备好画中画
  /// 时登记进去），不再从纹理复制。nil 为纹理方式。
  private var sink: NativeVideoSink?
  /// [sink] 不为 nil（worker 线程读，captureLock 保护）。
  private var usesSink = false

  /// 换输出方式：原生直出传它的输出目标，回到纹理传 nil。
  func setSink(_ sink: NativeVideoSink?) {
    dispatchPrecondition(condition: .onQueue(.main))
    guard self.sink !== sink else { return }
    self.sink?.pictureInPictureLayer = nil
    self.sink = sink
    captureLock.lock()
    usesSink = sink != nil
    captureLock.unlock()
    // 已在准备 / 显示画中画：新目标立刻接上这个层。
    if displayLayer.superlayer != nil { sink?.pictureInPictureLayer = displayLayer }
  }

  private lazy var controller: AVPictureInPictureController = {
    let source = AVPictureInPictureController.ContentSource(
      sampleBufferDisplayLayer: displayLayer,
      playbackDelegate: self
    )
    let controller = AVPictureInPictureController(contentSource: source)
    controller.delegate = self
    controller.canStartPictureInPictureAutomaticallyFromInline = true
    controller.requiresLinearPlayback = false
    return controller
  }()

  init(
    handle: OpaquePointer,
    stateCallback: @escaping (String, [String: Any]?) -> Void,
    presentationOwnershipCallback: @escaping (Bool) -> Void,
    renderBoundaryCallback: @escaping () -> UInt64,
    postDiscontinuityFrameCallback: @escaping () -> Void
  ) {
    self.handle = handle
    self.stateCallback = stateCallback
    self.presentationOwnershipCallback = presentationOwnershipCallback
    self.renderBoundaryCallback = renderBoundaryCallback
    self.postDiscontinuityFrameCallback = postDiscontinuityFrameCallback
    super.init()
    displayLayer.videoGravity = .resizeAspect
    configurePlaybackTimebase()
  }

  deinit {
    removeLifecycleObservers()
    stateObserver?.cancel()
    displayLayer.stopRequestingMediaData()
    pictureInPicturePossibleObservation?.invalidate()
    if Thread.isMainThread {
      displayLayer.removeFromSuperlayer()
    } else {
      let layer = displayLayer
      DispatchQueue.main.async { layer.removeFromSuperlayer() }
    }
  }

  /// VideoOutput 必须在 mpv core 销毁前调用。AVKit 的 delegate 回调可能比
  /// Player.dispose 晚到；清空 handle 并撤销 controller 后，任何晚到回调都只读
  /// 最后一份播放状态，不再访问已经释放的 mpv 指针。
  func invalidate() {
    dispatchPrecondition(condition: .onQueue(.main))
    requestGeneration += 1
    startRequested = false
    updateCapturePolicy { $0.dispose() }
    removeLifecycleObservers()
    stopStateObserver()
    pictureInPicturePossibleObservation?.invalidate()
    pictureInPicturePossibleObservation = nil
    if controller.isPictureInPictureActive {
      controller.stopPictureInPicture()
    }
    controller.canStartPictureInPictureAutomaticallyFromInline = false
    controller.delegate = nil
    handleLock.lock()
    handle = nil
    handleLock.unlock()
    detachDisplayLayer()
  }

  /// 仅在准备或显示 PiP 时复制 mpv 像素帧，避免普通播放长期承担额外内存带宽。
  var shouldCaptureFrame: Bool {
    captureLock.lock()
    defer { captureLock.unlock() }
    return capturePolicy.mode != .stopped
  }

  var captureGenerationIfRequested: UInt64? {
    captureLock.lock()
    // 原生直出：帧由 mpv 直接送进画中画的层，不从纹理复制。
    let admitted = !usesSink && capturePolicy.admitsFrame(
      at: ProcessInfo.processInfo.systemUptime
    )
    captureLock.unlock()
    return admitted ? frameGate.token : nil
  }

  /// 系统 PiP 活跃时由 display layer 独占呈现，Flutter 无需同步合成同一帧。
  var ownsPresentation: Bool {
    captureLock.lock()
    defer { captureLock.unlock() }
    return presentationOwned
  }

  /// Token captured before copying a pixel buffer. Discontinuities invalidate
  /// in-flight copies before they can reach the sample queue.
  var captureGeneration: UInt64 {
    frameGate.token
  }

  func enqueue(
    _ pixelBuffer: CVPixelBuffer,
    generation: UInt64,
    renderSerial: UInt64
  ) {
    guard shouldCaptureFrame else { return }
    guard let description = formatDescription(for: pixelBuffer) else { return }
    let snapshot = readFrameSnapshot()
    let presentationTime = CMTime(seconds: snapshot.position, preferredTimescale: 600)
    var timing = CMSampleTimingInfo(
      duration: .invalid,
      presentationTimeStamp: presentationTime,
      decodeTimeStamp: .invalid
    )
    var sample: CMSampleBuffer?
    guard
      CMSampleBufferCreateReadyWithImageBuffer(
        allocator: kCFAllocatorDefault,
        imageBuffer: pixelBuffer,
        formatDescription: description,
        sampleTiming: &timing,
        sampleBufferOut: &sample
      ) == noErr,
      let sample
    else { return }
    PictureInPictureSampleBuffer.configureForImmediateDisplay(sample)
    presentationLock.lock()
    defer { presentationLock.unlock() }
    enqueueLocked(
      PendingSample(
        sample: sample,
        snapshot: snapshot,
        generation: generation,
        renderSerial: renderSerial
      )
    )
  }

  private func enqueueLocked(_ candidate: PendingSample) {
    guard frameGate.accepts(candidate.generation),
      renderBoundary.accepts(candidate.renderSerial)
    else { return }
    let decision = timingPolicy.prepareFrame(candidate.snapshot)
    guard decision.acceptsFrame else { return }
    if displayLayer.status == .failed {
      displayLayer.flushAndRemoveImage()
    }
    guard displayLayer.isReadyForMoreMediaData else {
      pendingSample = candidate
      requestMediaDataWhenReadyLocked()
      return
    }
    pendingSample = nil
    stopRequestingMediaDataLocked()
    if decision.flush { displayLayer.flushAndRemoveImage() }
    displayLayer.enqueue(candidate.sample)
    lastPresentedFrame = PresentedFrame(
      position: candidate.snapshot.position,
      renderSerial: candidate.renderSerial
    )
    let committed = timingPolicy.commitFrame(candidate.snapshot)
    awaitingRestartReplay = false
    apply(committed, allowingFlush: false)
  }

  private func requestMediaDataWhenReadyLocked() {
    guard !readinessRequestActive else { return }
    readinessRequestActive = true
    displayLayer.requestMediaDataWhenReady(on: mediaDataQueue) { [weak self] in
      self?.drainPendingSample()
    }
  }

  private func drainPendingSample() {
    presentationLock.lock()
    guard let candidate = pendingSample else {
      stopRequestingMediaDataLocked()
      presentationLock.unlock()
      return
    }
    guard frameGate.accepts(candidate.generation),
      renderBoundary.accepts(candidate.renderSerial)
    else {
      pendingSample = nil
      stopRequestingMediaDataLocked()
      presentationLock.unlock()
      return
    }
    guard displayLayer.isReadyForMoreMediaData else {
      presentationLock.unlock()
      return
    }
    pendingSample = nil
    stopRequestingMediaDataLocked()
    enqueueLocked(candidate)
    presentationLock.unlock()
  }

  private func stopRequestingMediaDataLocked() {
    guard readinessRequestActive else { return }
    displayLayer.stopRequestingMediaData()
    readinessRequestActive = false
  }

  private func discardPendingSampleLocked() {
    pendingSample = nil
    stopRequestingMediaDataLocked()
  }

  private func updatePendingSampleStateLocked(
    with snapshot: PictureInPictureTimingPolicy.Snapshot
  ) {
    guard let pendingSample else { return }
    var current = snapshot
    current.position = pendingSample.snapshot.position
    self.pendingSample = PendingSample(
      sample: pendingSample.sample,
      snapshot: current,
      generation: pendingSample.generation,
      renderSerial: pendingSample.renderSerial
    )
  }

  func start() -> Bool {
    dispatchPrecondition(condition: .onQueue(.main))
    guard prepare() else { return false }
    if controller.isPictureInPictureActive || startRequested {
      return true
    }
    requestGeneration += 1
    let generation = requestGeneration
    startRequested = true
    updateCapturePolicy { $0.requestStart() }
    stateCallback("starting", nil)
    startWhenReady()
    // ContentSource 只有收到首个 sample 后才会变为 possible，因此等待渲染回调启动。
    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
      guard let self,
        self.startRequested,
        self.requestGeneration == generation
      else { return }
      self.reportFailure(domain: "AVPictureInPictureController", code: -2)
    }
    return true
  }

  /// 建立并持续喂给系统 PiP 内容源，但不主动显示系统小窗。
  ///
  /// `canStartPictureInPictureAutomaticallyFromInline` 只有在 controller 已创建、
  /// display layer 位于前台窗口且已有帧时才有效。应用内小窗阶段完成这些准备，
  /// 用户离开 App 时系统即可接管，而不会提前替换应用内小窗。
  func prepare() -> Bool {
    dispatchPrecondition(condition: .onQueue(.main))
    guard AVPictureInPictureController.isPictureInPictureSupported() else {
      reportFailure(domain: "AVPictureInPictureController", code: -1)
      return false
    }
    do {
      let session = AVAudioSession.sharedInstance()
      try session.setCategory(.playback, mode: .moviePlayback)
      try session.setActive(true)
    } catch {
      let error = error as NSError
      reportFailure(domain: error.domain, code: error.code)
      return false
    }
    // `AVPictureInPictureController.ContentSource` 不只需要 sample buffer，承载
    // buffer 的 layer 还必须属于前台 UIWindow 的可见图层树，否则
    // `isPictureInPicturePossible` 会一直保持 false。Flutter 正片仍由上层
    // Texture 展示；该 layer 插在根图层最底部，只作为系统 PiP 的内容源。
    guard attachDisplayLayerToActiveWindow() else {
      reportFailure(domain: "AVPictureInPictureController", code: -3)
      return false
    }
    // 原生直出：让 mpv 把同一帧也送进画中画的层。
    sink?.pictureInPictureLayer = displayLayer
    _ = controller
    observePictureInPicturePossibility()
    observeApplicationLifecycle()
    ensureStateObserver()
    let snapshot = readPlaybackSnapshot()
    presentationLock.lock()
    apply(timingPolicy.stateChanged(snapshot))
    presentationLock.unlock()
    updateCapturePolicy {
      $0.prepare(
        applicationActive: UIApplication.shared.applicationState == .active
      )
    }
    // 每次准备都让系统重读播放状态：从小窗回来时播放会短暂停一下再接着放，
    // 系统在那一瞬把「切后台自动画中画」关掉；这个停顿太短，状态监听未必能
    // 看到变化，不重读的话下次切后台就不会自动进小窗。
    controller.invalidatePlaybackState()
    return true
  }

  func stop() -> Bool {
    dispatchPrecondition(condition: .onQueue(.main))
    requestGeneration += 1
    if controller.isPictureInPictureActive {
      stoppingExplicitly = true
      controller.stopPictureInPicture()
      return true
    }
    guard startRequested || shouldCaptureFrame else { return false }
    startRequested = false
    updateCapturePolicy { $0.stop() }
    removeLifecycleObservers()
    stopStateObserver()
    detachDisplayLayer()
    stateCallback("stopped", nil)
    return true
  }

  private func attachDisplayLayerToActiveWindow() -> Bool {
    if displayLayer.superlayer != nil { return true }
    let scenes = UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .filter {
        $0.activationState == .foregroundActive ||
          $0.activationState == .foregroundInactive
      }
    let window = scenes
      .flatMap(\.windows)
      .first(where: \.isKeyWindow) ?? scenes.flatMap(\.windows).first
    guard let layer = window?.rootViewController?.view.layer else {
      return false
    }
    // Flutter Texture 才是应用内可见画面。PiP 的 sample-buffer layer 只需属于
    // 可见 UIWindow 图层树；限制为角落 1pt 承载区，避免透明 Flutter 区域透出
    // 第二个全屏视频画面。
    displayLayer.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
    layer.insertSublayer(displayLayer, at: 0)
    hostLayer = layer
    return true
  }

  /// Sample PTS、display layer 和 playback delegate 使用同一条影片时间轴。
  /// 只在准备、播放状态或 seek 改变时重同步；逐帧重置会让连续时钟跳变。
  private func configurePlaybackTimebase() {
    var timebase: CMTimebase?
    guard
      CMTimebaseCreateWithSourceClock(
        allocator: kCFAllocatorDefault,
        sourceClock: CMClockGetHostTimeClock(),
        timebaseOut: &timebase
      ) == noErr,
      let timebase
    else { return }
    playbackTimebase = timebase
    displayLayer.controlTimebase = timebase
    let snapshot = readPlaybackSnapshot()
    presentationLock.lock()
    apply(timingPolicy.stateChanged(snapshot))
    presentationLock.unlock()
  }

  private func apply(
    _ decision: PictureInPictureTimingPolicy.Decision,
    allowingFlush: Bool = true
  ) {
    if allowingFlush && decision.flush {
      displayLayer.flushAndRemoveImage()
    }
    guard let playbackTimebase else { return }
    if let anchor = decision.anchor, let rate = decision.rate {
      CMTimebaseSetRateAndAnchorTime(
        playbackTimebase,
        rate: rate,
        anchorTime: CMTime(seconds: anchor, preferredTimescale: 600),
        immediateSourceTime: CMClockGetTime(CMClockGetHostTimeClock())
      )
    } else if let rate = decision.rate {
      CMTimebaseSetRate(playbackTimebase, rate: rate)
    }
  }

  private func readPlaybackSnapshot() -> PictureInPictureTimingPolicy.Snapshot {
    handleLock.lock()
    defer { handleLock.unlock() }
    guard let handle else {
      return cachedSnapshot
    }
    var position = cachedPosition
    var duration = cachedDuration
    var paused: Int32 = cachedPaused ? 1 : 0
    var buffering: Int32 = cachedBuffering ? 1 : 0
    var coreIdle: Int32 = cachedCoreIdle ? 1 : 0
    var seeking: Int32 = cachedSeeking ? 1 : 0
    var speed = cachedSpeed
    mpv_get_property(handle, "time-pos", MPV_FORMAT_DOUBLE, &position)
    mpv_get_property(handle, "duration", MPV_FORMAT_DOUBLE, &duration)
    mpv_get_property(handle, "pause", MPV_FORMAT_FLAG, &paused)
    mpv_get_property(handle, "paused-for-cache", MPV_FORMAT_FLAG, &buffering)
    mpv_get_property(handle, "core-idle", MPV_FORMAT_FLAG, &coreIdle)
    mpv_get_property(handle, "seeking", MPV_FORMAT_FLAG, &seeking)
    mpv_get_property(handle, "speed", MPV_FORMAT_DOUBLE, &speed)
    if position.isFinite && position >= 0 { cachedPosition = position }
    if duration.isFinite && duration > 0 { cachedDuration = duration }
    cachedPaused = paused != 0
    cachedCoreIdle = coreIdle != 0
    cachedBuffering = buffering != 0 || (cachedCoreIdle && paused == 0)
    cachedSeeking = seeking != 0
    if speed.isFinite && speed > 0 { cachedSpeed = speed }
    return cachedSnapshot
  }

  private var cachedSnapshot: PictureInPictureTimingPolicy.Snapshot {
    PictureInPictureTimingPolicy.Snapshot(
      position: cachedPosition,
      duration: cachedDuration,
      paused: cachedPaused,
      buffering: cachedBuffering,
      seeking: cachedSeeking,
      speed: cachedSpeed
    )
  }

  /// Render callbacks are frame-paced; only media time is sampled here. The
  /// separate mpv client keeps the slower-changing playback flags current.
  private func readFrameSnapshot() -> PictureInPictureTimingPolicy.Snapshot {
    handleLock.lock()
    defer { handleLock.unlock() }
    if let handle {
      var position = cachedPosition
      if mpv_get_property(handle, "time-pos", MPV_FORMAT_DOUBLE, &position) >= 0,
        position.isFinite, position >= 0
      {
        cachedPosition = position
      }
    }
    return cachedSnapshot
  }

  private func playbackStateChanged(
    _ event: PictureInPictureStateObserver.Event,
    epoch: UInt64
  ) {
    let snapshot = readPlaybackSnapshot()
    presentationLock.lock()
    guard epoch == stateObserverEpoch else {
      presentationLock.unlock()
      return
    }
    let decision: PictureInPictureTimingPolicy.Decision
    switch event {
    case .discontinuity:
      let preservesNativeTarget = nativeSeek.pending
      if preservesNativeTarget {
        // The delegate established this boundary before issuing mpv_set_property.
        // Replacing it here could reject a sole paused target frame.
        decision = timingPolicy.beginDiscontinuity(
          at: snapshot.position,
          preservingPendingSeek: true
        )
      } else {
        let certifiedTargetSerial = certifiedTargetSerial(for: snapshot)
        decision = beginDiscontinuityLocked(
          at: snapshot.position,
          preservingPendingSeek: false
        )
        if let certifiedTargetSerial {
          renderBoundary.allowRendered(certifiedTargetSerial)
        }
      }
    case .playbackRestarted:
      nativeSeek.playbackRestarted()
      advanceCaptureGeneration()
      discardPendingSampleLocked()
      awaitingRestartReplay = true
      decision = timingPolicy.playbackRestarted(snapshot)
    case .stateChanged:
      updatePendingSampleStateLocked(with: snapshot)
      decision = timingPolicy.stateChanged(snapshot)
    }
    apply(decision)
    // App 里暂停 / 播放：告诉系统重新读播放状态。否则系统一直以为暂停着，
    // 切后台不会自动进画中画（只在小窗里点播放时才会刷新）。
    // 时长变了（起播后才拿到、换了下一集）：系统只在被告知时重读可播放范围，
    // 不说的话小窗一直是没有进度的直播样式，或停在上一集的长度。
    let rangeChanged = PictureInPictureTimingPolicy.playbackRangeChanged(
      from: lastNotifiedDuration,
      to: snapshot.duration
    )
    if rangeChanged {
      lastNotifiedDuration = PictureInPictureTimingPolicy.playbackRange(snapshot.duration)
    }
    if snapshot.paused != lastNotifiedPaused || rangeChanged {
      lastNotifiedPaused = snapshot.paused
      DispatchQueue.main.async { [weak self] in
        self?.controller.invalidatePlaybackState()
      }
    }
    let isPlaybackRestart: Bool
    if case .playbackRestarted = event {
      isPlaybackRestart = true
    } else {
      isPlaybackRestart = false
    }
    let shouldPrimeRetainedFrame =
      isPlaybackRestart || (awaitingRestartReplay && !snapshot.seeking)
    presentationLock.unlock()
    if shouldPrimeRetainedFrame {
      postDiscontinuityFrameCallback()
    }
  }

  private func ensureStateObserver() {
    guard stateObserver == nil else { return }
    handleLock.lock()
    let currentHandle = handle
    handleLock.unlock()
    guard let currentHandle else { return }
    presentationLock.lock()
    stateObserverEpoch &+= 1
    timingPolicy = PictureInPictureTimingPolicy()
    nativeSeek = PictureInPictureNativeSeekTracker()
    awaitingRestartReplay = false
    renderBoundary.reset()
    discardPendingSampleLocked()
    let epoch = stateObserverEpoch
    presentationLock.unlock()
    stateObserver = PictureInPictureStateObserver(
      handle: currentHandle,
      callback: { [weak self] event in
        self?.playbackStateChanged(event, epoch: epoch)
      }
    )
  }

  private func stopStateObserver() {
    stateObserver?.cancel()
    stateObserver = nil
    presentationLock.lock()
    stateObserverEpoch &+= 1
    timingPolicy = PictureInPictureTimingPolicy()
    nativeSeek = PictureInPictureNativeSeekTracker()
    lastPresentedFrame = nil
    awaitingRestartReplay = false
    renderBoundary.reset()
    discardPendingSampleLocked()
    advanceCaptureGeneration()
    presentationLock.unlock()
  }

  private func advanceCaptureGeneration() {
    frameGate.advance()
  }

  private func beginDiscontinuityLocked(
    at position: Double,
    preservingPendingSeek: Bool
  ) -> PictureInPictureTimingPolicy.Decision {
    advanceCaptureGeneration()
    discardPendingSampleLocked()
    awaitingRestartReplay = false
    let boundary = renderBoundaryCallback()
    renderBoundary.requireRender(after: boundary)
    return timingPolicy.beginDiscontinuity(
      at: position,
      preservingPendingSeek: preservingPendingSeek
    )
  }

  private func certifiedTargetSerial(
    for snapshot: PictureInPictureTimingPolicy.Snapshot
  ) -> UInt64? {
    guard !snapshot.seeking, snapshot.position.isFinite, snapshot.position >= 0 else {
      return nil
    }
    let currentSerial = renderBoundaryCallback()
    let pendingFrame = pendingSample.map {
      PresentedFrame(position: $0.snapshot.position, renderSerial: $0.renderSerial)
    }
    return [pendingFrame, lastPresentedFrame]
      .compactMap { $0 }
      .filter {
        $0.renderSerial == currentSerial && abs($0.position - snapshot.position) <= 0.25
      }
      .map(\.renderSerial)
      .max()
  }

  private func detachDisplayLayer() {
    guard Thread.isMainThread else {
      DispatchQueue.main.async { [weak self] in self?.detachDisplayLayer() }
      return
    }
    // 不再准备画中画：mpv 别再往这个层送帧。
    sink?.pictureInPictureLayer = nil
    presentationLock.lock()
    discardPendingSampleLocked()
    displayLayer.flushAndRemoveImage()
    presentationLock.unlock()
    displayLayer.removeFromSuperlayer()
    hostLayer = nil
  }

  private func startWhenReady() {
    dispatchPrecondition(condition: .onQueue(.main))
    if hostLayer != nil {
      displayLayer.frame = CGRect(x: 0, y: 0, width: 1, height: 1)
    }
    guard startRequested,
      !controller.isPictureInPictureActive,
      controller.isPictureInPicturePossible
    else { return }
    startRequested = false
    controller.startPictureInPicture()
  }

  /// `isPictureInPicturePossible` 在首个 sample 入队后异步变化。App 进入
  /// inactive 后 mpv 可能不再产生下一帧，因此不能只靠 enqueue 再次检查。
  private func observePictureInPicturePossibility() {
    guard pictureInPicturePossibleObservation == nil else { return }
    pictureInPicturePossibleObservation = controller.observe(
      \.isPictureInPicturePossible,
      options: [.initial, .new]
    ) { [weak self] _, change in
      guard change.newValue == true else { return }
      let start: () -> Void = { [weak self] in self?.startWhenReady() }
      if Thread.isMainThread {
        start()
      } else {
        DispatchQueue.main.async(execute: start)
      }
    }
  }

  private func formatDescription(
    for pixelBuffer: CVPixelBuffer
  ) -> CMVideoFormatDescription? {
    if let cachedFormatDescription,
      CMVideoFormatDescriptionMatchesImageBuffer(
        cachedFormatDescription,
        imageBuffer: pixelBuffer
      )
    {
      return cachedFormatDescription
    }
    var description: CMVideoFormatDescription?
    guard
      CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: kCFAllocatorDefault,
        imageBuffer: pixelBuffer,
        formatDescriptionOut: &description
      ) == noErr,
      let description
    else { return nil }
    cachedFormatDescription = description
    return description
  }

  private func updateCapturePolicy(
    _ update: (inout PictureInPictureCapturePolicy) -> Void
  ) {
    captureLock.lock()
    update(&capturePolicy)
    captureLock.unlock()
  }

  private func observeApplicationLifecycle() {
    guard lifecycleObservers.isEmpty else { return }
    let center = NotificationCenter.default
    lifecycleObservers = [
      center.addObserver(
        forName: UIApplication.willResignActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        self?.updateCapturePolicy { $0.setApplicationActive(false) }
        self?.postDiscontinuityFrameCallback()
      },
      center.addObserver(
        forName: UIApplication.didBecomeActiveNotification,
        object: nil,
        queue: .main
      ) { [weak self] _ in
        guard let self else { return }
        self.updateCapturePolicy { $0.setApplicationActive(true) }
        // 直接点开 App（没点小窗的返回按钮）：同样把画面收回 App，走与返回
        // 按钮相同的恢复流程，不留着一个小窗。
        if self.controller.isPictureInPictureActive {
          self.controller.stopPictureInPicture()
        }
      },
    ]
  }

  private func removeLifecycleObservers() {
    let observers = lifecycleObservers
    lifecycleObservers.removeAll()
    for observer in observers {
      NotificationCenter.default.removeObserver(observer)
    }
  }

  private func setPresentationOwned(_ value: Bool) {
    captureLock.lock()
    let changed = presentationOwned != value
    presentationOwned = value
    captureLock.unlock()
    if changed { presentationOwnershipCallback(value) }
  }

  private func reportFailure(domain: String, code: Int) {
    requestGeneration += 1
    startRequested = false
    updateCapturePolicy { $0.stop() }
    removeLifecycleObservers()
    stopStateObserver()
    detachDisplayLayer()
    stateCallback("failed", ["domain": domain, "code": code])
  }

  func pictureInPictureControllerDidStartPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    updateCapturePolicy { $0.setPictureInPictureActive(true) }
    setPresentationOwned(true)
    pictureInPictureController.invalidatePlaybackState()
    stateCallback("active", nil)
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    let error = error as NSError
    reportFailure(domain: error.domain, code: error.code)
  }

  func pictureInPictureControllerWillStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    stateCallback("stopping", nil)
  }

  func pictureInPictureControllerDidStopPictureInPicture(
    _ pictureInPictureController: AVPictureInPictureController
  ) {
    let shouldStop = stoppingExplicitly
    stoppingExplicitly = false
    updateCapturePolicy {
      $0.setPictureInPictureActive(false)
      if shouldStop { $0.stop() }
    }
    setPresentationOwned(false)
    if shouldStop {
      removeLifecycleObservers()
      stopStateObserver()
      detachDisplayLayer()
    } else {
      // 同上：恢复回 App 后的播放状态以 mpv 为准，让系统重读一次。
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
        pictureInPictureController.invalidatePlaybackState()
      }
    }
    stateCallback("stopped", nil)
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    setPlaying playing: Bool
  ) {
    handleLock.lock()
    cachedPaused = !playing
    if let handle {
      var paused: Int32 = playing ? 0 : 1
      mpv_set_property(handle, "pause", MPV_FORMAT_FLAG, &paused)
    }
    handleLock.unlock()
    let snapshot = readPlaybackSnapshot()
    presentationLock.lock()
    apply(timingPolicy.stateChanged(snapshot))
    presentationLock.unlock()
    pictureInPictureController.invalidatePlaybackState()
  }

  func pictureInPictureControllerIsPlaybackPaused(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> Bool {
    readPlaybackSnapshot().paused
  }

  func pictureInPictureControllerTimeRangeForPlayback(
    _ pictureInPictureController: AVPictureInPictureController
  ) -> CMTimeRange {
    let duration = readPlaybackSnapshot().duration
    if duration.isFinite && duration > 0 {
      return CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 600))
    }
    return CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    skipByInterval skipInterval: CMTime,
    completion: @escaping () -> Void
  ) {
    defer { completion() }
    let snapshot = readPlaybackSnapshot()
    let offset = CMTimeGetSeconds(skipInterval)
    presentationLock.lock()
    guard let request = timingPolicy.seek(
      from: snapshot.position,
      by: offset,
      duration: snapshot.duration
    ) else {
      presentationLock.unlock()
      return
    }
    nativeSeek.issued()
    apply(
      beginDiscontinuityLocked(
        at: request.origin,
        preservingPendingSeek: true
      )
    )
    presentationLock.unlock()

    stateCallback("seek", [
      "originSeconds": request.origin,
      "targetSeconds": request.target,
    ])
    var target = request.target
    handleLock.lock()
    let result: Int32
    if let handle {
      result = mpv_set_property(handle, "time-pos", MPV_FORMAT_DOUBLE, &target)
    } else {
      result = -1
    }
    handleLock.unlock()
    if result < 0 {
      let current = readPlaybackSnapshot()
      presentationLock.lock()
      nativeSeek.failed()
      renderBoundary.reset()
      awaitingRestartReplay = false
      apply(timingPolicy.recoverFailedSeek(with: current))
      presentationLock.unlock()
      postDiscontinuityFrameCallback()
    }
    pictureInPictureController.invalidatePlaybackState()
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler:
      @escaping (Bool) -> Void
  ) {
    // 系统负责把 App 拉回前台；Flutter 根级 coordinator 随后恢复对应详情页，
    // 并把同一个 PlayerSession 重新嵌入，避免落在无关页面或重新打开媒体。
    completionHandler(true)
  }

  func pictureInPictureController(
    _ pictureInPictureController: AVPictureInPictureController,
    didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {}
}
