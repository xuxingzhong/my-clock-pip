import AVKit
import Combine
import SwiftUI

final class PiPClock: NSObject, ObservableObject {
    enum State: Equatable { case ready, starting, active, stopping, unsupported }
    @Published private(set) var state: State = .ready
    @Published private(set) var errorMessage: String?
    let displayLayer = AVSampleBufferDisplayLayer()
    let clock = PreciseClock()
    private var controller: AVPictureInPictureController?
    private var observation: NSKeyValueObservation?
    private var startTimeout: DispatchWorkItem?
    private var observers: [NSObjectProtocol] = []
    private var foreground = true
    private var issuedStart = false
    private weak var preview: UIView?
    private var floatingContent: AVPictureInPictureVideoCallViewController?
    private var preferredSize = ClockLayout.strip.preferredSize
    private let floatingLayer = AVSampleBufferDisplayLayer()
    // These values are only read/written on the rendering queue.
    private let queue = DispatchQueue(label: "clock.frames", qos: .userInteractive)
    private var timer: DispatchSourceTimer?
    private var renderer: FrameRenderer?
    private var configuration = ClockSettings()
    private var showFloating = false
    private var showPreview = true
    private var rendering = false
    private var failures = 0

    override init() {
        super.init()
        displayLayer.videoGravity = .resizeAspect
        var timebase: CMTimebase?
        if CMTimebaseCreateWithSourceClock(allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase) == noErr,
           let timebase {
            CMTimebaseSetTime(timebase, time: CMClockGetTime(CMClockGetHostTimeClock()))
            CMTimebaseSetRate(timebase, rate: 1)
            displayLayer.controlTimebase = timebase
        }
        floatingLayer.videoGravity = .resizeAspect
        floatingLayer.controlTimebase = displayLayer.controlTimebase
        if !AVPictureInPictureController.isPictureInPictureSupported() { state = .unsupported }
        observe(UIApplication.didEnterBackgroundNotification) { [weak self] _ in
            guard let self else { return }
            self.foreground = false
            self.setRendering(self.state == .active || self.state == .starting)
        }
        observe(UIApplication.willEnterForegroundNotification) { [weak self] _ in
            guard let self else { return }
            self.foreground = true; self.setRendering(true)
        }
        observe(UIApplication.significantTimeChangeNotification) { [weak self] _ in self?.clock.reset() }
        observe(AVAudioSession.interruptionNotification) { [weak self] notification in
            guard let self, let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            self.errorMessage = "画中画被系统音频中断，请回到应用重新开启。"
            self.stop()
        }
        observe(AVAudioSession.mediaServicesWereResetNotification) { [weak self] _ in
            self?.errorMessage = "系统媒体服务已重置，请重新开启悬浮倒计时。"
            self?.stop()
        }
    }
    private func observe(_ name: Notification.Name, using handler: @escaping (Notification) -> Void) {
        observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main, using: handler))
    }
    // The inline preview is the transition anchor. The content controller has
    // its own display layer, so no video transport or seekable timeline is needed.
    @MainActor
    private func prepareController(for anchor: UIView) {
        guard controller == nil else { return }
        let content = AVPictureInPictureVideoCallViewController()
        content.preferredContentSize = preferredSize
        let surface = ClockPreviewUIView(frame: content.view.bounds)
        surface.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        surface.videoLayer = floatingLayer
        surface.layer.addSublayer(floatingLayer)
        content.view.addSubview(surface)
        floatingContent = content

        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: anchor, contentViewController: content)
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        pip.canStartPictureInPictureAutomaticallyFromInline = false
        controller = pip
        observation = pip.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.tryStart() }
        }
    }

    @MainActor
    func configure(_ settings: ClockSettings) {
        if preferredSize != settings.layout.preferredSize {
            preferredSize = settings.layout.preferredSize
            floatingContent?.preferredContentSize = preferredSize
        }
        queue.async { [weak self] in
            guard let self else { return }
            let layoutChanged = self.configuration.layout != settings.layout
            let fpsChanged = self.configuration.framesPerSecond != settings.framesPerSecond
            self.configuration = settings
            if layoutChanged { self.renderer = nil; self.displayLayer.flush(); self.floatingLayer.flush() }
            if fpsChanged, self.rendering { self.startTimer() }
        }
    }
    func attachPreview(_ view: UIView) {
        preview = view
        setRendering(true)
    }
    func clearError() { errorMessage = nil }
    @MainActor
    func start() {
        guard state == .ready else { return }
        guard let preview, preview.window != nil else {
            errorMessage = "请返回倒计时预览后再试。"
            return
        }
        errorMessage = nil
        issuedStart = false
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            errorMessage = "无法启用画中画音频会话：\(error.localizedDescription)"; return
        }
        state = .starting
        prepareController(for: preview)
        queue.async { [weak self] in
            guard let self else { return }
            self.failures = 0
            self.showFloating = true
            self.render()
        }
        setRendering(true)
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.state == .starting else { return }
            self.fail("画中画未能启动。请确保倒计时预览可见，关闭其他画中画视频，然后重试。")
        }
        startTimeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: timeout)
        tryStart()
    }
    private func tryStart() {
        guard state == .starting, !issuedStart, let controller, controller.isPictureInPicturePossible else { return }
        issuedStart = true
        controller.startPictureInPicture()
    }
    func stop() {
        startTimeout?.cancel(); startTimeout = nil
        if controller?.isPictureInPictureActive == true || issuedStart {
            state = .stopping; controller?.stopPictureInPicture()
        } else { finishStop() }
    }
    private func fail(_ message: String) {
        errorMessage = message
        controller?.stopPictureInPicture()
        finishStop()
    }
    private func finishStop() {
        startTimeout?.cancel(); startTimeout = nil
        observation = nil
        controller?.delegate = nil
        controller = nil
        floatingContent = nil
        floatingLayer.removeFromSuperlayer()
        state = AVPictureInPictureController.isPictureInPictureSupported() ? .ready : .unsupported
        issuedStart = false
        queue.async { [weak self] in
            self?.showFloating = false
            self?.floatingLayer.flushAndRemoveImage()
        }
        setRendering(foreground)
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
    private func setRendering(_ enabled: Bool) {
        let inline = foreground
        queue.async { [weak self] in
            guard let self else { return }
            if self.showPreview && !inline { self.displayLayer.flush() }
            self.showPreview = inline
            self.rendering = enabled
            if enabled { if self.timer == nil { self.startTimer() } }
            else { self.timer?.cancel(); self.timer = nil }
        }
    }
    private func startTimer() {
        timer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .nanoseconds(1_000_000_000 / configuration.framesPerSecond), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            autoreleasepool { self?.render() }
        }
        self.timer = timer; timer.resume()
    }
    private func render() {
        func ready(_ layer: AVSampleBufferDisplayLayer) -> Bool {
            if layer.status == .failed { layer.flush() }
            return layer.isReadyForMoreMediaData
        }
        // An offscreen preview can stall. It must never throttle the PiP layer.
        let toFloating = showFloating && ready(floatingLayer)
        let toPreview = showPreview && ready(displayLayer)
        guard toFloating || toPreview else { return }
        do {
            if renderer == nil { renderer = try FrameRenderer(layout: configuration.layout) }
            let reading = clock.reading(network: configuration.networkTime, offsetMilliseconds: configuration.offsetMilliseconds)
            if let sample = try renderer?.makeFrame(settings: configuration, reading: reading) {
                if toFloating { floatingLayer.enqueue(sample) }
                if toPreview { displayLayer.enqueue(sample) }
                failures = 0
            }
        } catch {
            failures += 1
            if failures >= 3 {
                timer?.cancel(); timer = nil; rendering = false
                DispatchQueue.main.async { [weak self] in
                    self?.fail("倒计时画面渲染失败，请重新开启。\(error.localizedDescription)")
                    self?.setRendering(false)
                }
            }
        }
    }
    deinit {
        timer?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
    }
}

extension PiPClock: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard pictureInPictureController === controller, state == .starting else { pictureInPictureController.stopPictureInPicture(); return }
        startTimeout?.cancel(); startTimeout = nil
        state = .active; setRendering(true)
    }
    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        if pictureInPictureController === controller { finishStop() }
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        guard pictureInPictureController === controller else { return }
        fail("画中画启动失败：\(error.localizedDescription)")
    }
    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                   restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        completionHandler(displayLayer.superlayer != nil)
    }
}

private final class ClockPreviewUIView: UIView {
    var videoLayer: AVSampleBufferDisplayLayer?
    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin(); CATransaction.setDisableActions(true)
        videoLayer?.frame = bounds
        CATransaction.commit()
    }
}
struct ClockPreview: UIViewRepresentable {
    let pip: PiPClock
    func makeUIView(context: Context) -> UIView {
        let view = ClockPreviewUIView()
        view.backgroundColor = UIColor(red: 0.047, green: 0.059, blue: 0.071, alpha: 1)
        view.videoLayer = pip.displayLayer
        view.layer.addSublayer(pip.displayLayer)
        pip.attachPreview(view)
        return view
    }
    func updateUIView(_ uiView: UIView, context: Context) { uiView.setNeedsLayout() }
}
