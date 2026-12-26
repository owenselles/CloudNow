// NOTE: Requires WebRTC SPM package (https://github.com/livekit/webrtc-xcframework)

@preconcurrency import AVFoundation
import AVKit
@preconcurrency import CoreVideo
@preconcurrency import LiveKitWebRTC
import os
import UIKit

private nonisolated let videoLog = Logger(subsystem: "com.owenselles.CloudNow2", category: "Video")

nonisolated struct LatestFrameMailbox<Element> {
    enum StoreResult {
        case stored(replacing: Element?)
        case rejected(Element)
    }

    private var pending: Element?
    private(set) var isTerminated = false

    var hasPending: Bool {
        pending != nil
    }

    mutating func store(_ element: Element) -> StoreResult {
        guard !isTerminated else { return .rejected(element) }
        let replaced = pending
        pending = element
        return .stored(replacing: replaced)
    }

    mutating func storeIfEmpty(_ element: Element) -> Bool {
        guard !isTerminated, pending == nil else { return false }
        pending = element
        return true
    }

    mutating func take() -> Element? {
        defer { pending = nil }
        return pending
    }

    mutating func flush() -> Element? {
        take()
    }

    mutating func teardown() -> Element? {
        isTerminated = true
        return take()
    }
}

nonisolated struct VideoRendererDrainSchedule: Sendable {
    private(set) var isScheduled = false
    private(set) var identifier: UInt64 = 0

    mutating func beginIfNeeded() -> Bool {
        guard !isScheduled else { return false }
        identifier &+= 1
        isScheduled = true
        return true
    }

    mutating func finish() {
        isScheduled = false
    }

    func isCurrent(_ identifier: UInt64) -> Bool {
        isScheduled && self.identifier == identifier
    }
}

nonisolated struct VideoRendererFlushRequest: Equatable, Sendable {
    let generation: UInt64
    let removeDisplayedImage: Bool
}

nonisolated struct VideoRendererFlushPlan: Sendable {
    enum Completion: Equatable {
        case ignored
        case finished
        case followUp(VideoRendererFlushRequest)
    }

    private(set) var activeRequest: VideoRendererFlushRequest?
    private(set) var pendingRequest: VideoRendererFlushRequest?
    private var terminalFollowUp: VideoRendererFlushRequest?

    var hasScheduledWork: Bool {
        activeRequest != nil || pendingRequest != nil || terminalFollowUp != nil
    }

    mutating func begin(
        _ request: VideoRendererFlushRequest,
        activeEnqueues: Int
    ) -> VideoRendererFlushRequest? {
        precondition(!hasScheduledWork)
        if activeEnqueues == 0 {
            activeRequest = request
            return request
        }
        pendingRequest = request
        return nil
    }

    mutating func upgradeToTerminal(
        _ request: VideoRendererFlushRequest,
        activeEnqueues: Int
    ) -> VideoRendererFlushRequest? {
        if pendingRequest != nil {
            pendingRequest = request
            return nil
        }
        if let activeRequest {
            if !activeRequest.removeDisplayedImage {
                terminalFollowUp = request
            }
            return nil
        }
        if activeEnqueues == 0 {
            activeRequest = request
            return request
        }
        pendingRequest = request
        return nil
    }

    mutating func activatePendingAfterEnqueuesDrain() -> VideoRendererFlushRequest? {
        guard activeRequest == nil, let pendingRequest else { return nil }
        activeRequest = pendingRequest
        self.pendingRequest = nil
        return pendingRequest
    }

    mutating func complete(_ request: VideoRendererFlushRequest) -> Completion {
        guard activeRequest == request else { return .ignored }
        activeRequest = nil
        if let terminalFollowUp {
            self.terminalFollowUp = nil
            activeRequest = terminalFollowUp
            return .followUp(terminalFollowUp)
        }
        return .finished
    }
}

// MARK: - VideoSurfaceView

/// Full-screen video renderer.
/// Uses AVSampleBufferDisplayLayer as the backing layer (reliable on tvOS).
/// LKRTCMTLVideoView (MTKView wrapper) does not render on tvOS — bypassed entirely.
///
/// Also acts as first responder for hardware keyboard input and pointer (mouse)
/// input, forwarding events to `inputHandler` as GFN protocol packets.
final class VideoSurfaceView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    private var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    private let pipelineDiagnostics = VideoPipelineDiagnostics()
    private lazy var renderer = WebRTCFrameRenderer(diagnostics: pipelineDiagnostics)
    private var hdrDisplayFrameRate: Int?
    private var appliedDisplayCriteria: AVDisplayCriteria?
    private var currentTrack: LKRTCVideoTrack?
    private var notificationTokens: [NSObjectProtocol] = []
    private var activeRemoteTouch: UITouch?
    private var lastRemoteTouchLocation: CGPoint?
    private var remoteSelectMouseDown = false
    #if os(visionOS)
        private let gameControllerInteraction = GCEventInteraction()
    #endif

    private static let remoteTouchSensitivity: CGFloat = 1.0

    /// Set by GFNStreamController once the input data channel handshake completes.
    weak var inputHandler: InputEventHandler?

    /// Called when the user presses the Menu button on the Siri Remote.
    /// GFNStreamController sets this to toggle the overlay rather than letting
    /// the press bubble up to the system (which opens the Apple TV control center).
    var menuPressHandler: (() -> Void)?

    var onDecodedVideoFormatChanged: (@Sendable (DecodedVideoFormat) -> Void)? {
        didSet {
            let handler = onDecodedVideoFormatChanged
            renderer.onDecodedVideoFormatChanged = { format in
                handler?(format)
            }
        }
    }

    /// When true, an extended gamepad owns input. UIKit presses from the controller
    /// (e.g. Options mapping to .playPause) are suppressed to avoid double-firing the overlay.
    var gamepadModeActive = false {
        didSet {
            if gamepadModeActive {
                cancelRemoteMouseTracking()
            }
        }
    }

    /// Tracks whether the pause overlay is currently visible. Used to decide whether a
    /// .menu press should close the overlay or be silently consumed.
    var overlayVisible: Bool = false {
        didSet {
            if overlayVisible {
                cancelRemoteMouseTracking()
            }
            #if os(visionOS)
                gameControllerInteraction.handledEventTypes = overlayVisible ? [] : .gamepad
            #endif
        }
    }

    var videoTrack: LKRTCVideoTrack? {
        didSet {
            guard oldValue !== videoTrack else { return }
            let hadTrack = currentTrack != nil
            currentTrack?.remove(renderer)
            if hadTrack {
                renderer.reset(preservingDisplayedImage: videoTrack != nil)
            }
            currentTrack = videoTrack
            if let track = videoTrack {
                track.add(renderer)
                videoLog.info("[VideoSurfaceView] Track attached")
            } else {
                clearDisplayCriteria()
            }
        }
    }

    func captureDiagnostics(_ completion: @escaping @Sendable (VideoPipelineSnapshot) -> Void) {
        renderer.capturePerformanceMetrics { [pipelineDiagnostics] in
            completion(pipelineDiagnostics.snapshot())
        }
    }

    /// Submit native decoder output to the same inspection, pacing and display path as RTC.
    func nativeFrameSink() -> @Sendable (CVPixelBuffer) -> Void {
        { [renderer] buffer in
            renderer.submit(VideoFrameInput(native: buffer))
        }
    }

    func setDiagnosticsEnabled(_ enabled: Bool) {
        pipelineDiagnostics.setEnabled(enabled)
    }

    func setAdaptiveFramePacing(_ enabled: Bool, frameRate: Int) {
        renderer.setAdaptiveFramePacing(enabled, frameRate: frameRate)
    }

    func enableHDRDisplayMatching(frameRate: Int) {
        guard hdrDisplayFrameRate != frameRate else { return }
        hdrDisplayFrameRate = frameRate
        applyDisplayCriteria(for: renderer.currentInspection)
    }

    func matchDisplayToCurrentFormat() -> DecodedVideoFormat? {
        // A track can detach or change again before the main queue processes this notification.
        guard currentTrack != nil else { return nil }
        return applyDisplayCriteria(for: renderer.currentInspection)
    }

    @discardableResult
    func applyDisplayCriteria(for inspection: DecodedVideoFormatInspectionCache) -> DecodedVideoFormat? {
        guard let hdrDisplayFrameRate else { return nil }
        let format = inspection.gfnDisplayFormat
        guard format?.mode == .hdr10, let description = inspection.cachedFormatDescription, let window else {
            clearDisplayCriteria()
            return format
        }
        let manager = window.avDisplayManager
        manager.preferredDisplayCriteria = AVDisplayCriteria(
            refreshRate: Float(hdrDisplayFrameRate), formatDescription: description
        )
        appliedDisplayCriteria = manager.preferredDisplayCriteria
        return format
    }

    private func clearDisplayCriteria() {
        guard let appliedDisplayCriteria else { return }
        if let manager = window?.avDisplayManager, manager.preferredDisplayCriteria === appliedDisplayCriteria {
            manager.preferredDisplayCriteria = nil
        }
        self.appliedDisplayCriteria = nil
    }

    /// Clears renderer and input ownership when SwiftUI dismantles the representable. The stream
    /// controller may temporarily retain this view while reconnecting, so teardown must not rely
    /// solely on UIKit deallocation.
    func prepareForDismantle() {
        resignFirstResponder()
        cancelRemoteMouseTracking()
        videoTrack = nil
        renderer.teardown()
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
        notificationTokens.removeAll()
        inputHandler = nil
        menuPressHandler = nil
        onDecodedVideoFormatChanged = nil
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        backgroundColor = .black
        displayLayer.videoGravity = .resizeAspectFill
        displayLayer.controlTimebase = nil
        #if os(visionOS)
            gameControllerInteraction.handledEventTypes = overlayVisible ? [] : .gamepad
            gameControllerInteraction.receivesEventsInView = false
            addInteraction(gameControllerInteraction)
        #endif

        let sampleBufferRenderer = displayLayer.sampleBufferRenderer
        renderer.sampleBufferRenderer = sampleBufferRenderer
        notificationTokens = [
            NotificationCenter.default.addObserver(
                forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
                object: sampleBufferRenderer,
                queue: nil
            ) { [weak renderer] _ in
                renderer?.recoverAfterFailure()
            },
            NotificationCenter.default.addObserver(
                forName: AVSampleBufferVideoRenderer.requiresFlushToResumeDecodingDidChangeNotification,
                object: sampleBufferRenderer,
                queue: nil
            ) { [weak renderer] _ in
                renderer?.recoverIfRequired()
            },
            NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: nil
            ) { [weak renderer] _ in
                renderer?.recoverIfRequired()
            },
        ]
    }

    isolated deinit {
        notificationTokens.forEach(NotificationCenter.default.removeObserver)
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if window !== newWindow {
            clearDisplayCriteria()
        }
        super.willMove(toWindow: newWindow)
    }

    /// Become first responder as soon as the view enters a window so hardware
    /// keyboard events are directed here rather than the focus engine.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            if hdrDisplayFrameRate != nil {
                applyDisplayCriteria(for: renderer.currentInspection)
            }
            becomeFirstResponder()
        }
    }

    // MARK: - First Responder / Keyboard

    override var canBecomeFirstResponder: Bool {
        true
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if press.type == .menu {
                // Always consume .menu — never let it bubble to the system as a back/dismiss
                // gesture. Use it as the universal overlay toggle so the user can both open
                // and close the diagnostics overlay from Siri Remote or a controller.
                menuPressHandler?()
                handled = true
            } else if press.type == .playPause {
                // Play/Pause also toggles the overlay so Siri Remote users always have a
                // direct way to open diagnostics, even when a controller is connected.
                menuPressHandler?()
                handled = true
            } else if press.type == .select, remoteMouseInputEnabled {
                inputHandler?.sendMouseButton(down: true, button: 1)
                remoteSelectMouseDown = true
                handled = true
            } else if let key = press.key {
                inputHandler?.sendKeyEvent(
                    down: true,
                    keyCode: key.keyCode,
                    modifiers: key.modifierFlags
                )
                handled = true
            }
        }
        if !handled {
            super.pressesBegan(presses, with: event)
        }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handled = false
        for press in presses {
            if press.type == .select, remoteSelectMouseDown {
                inputHandler?.sendMouseButton(down: false, button: 1)
                remoteSelectMouseDown = false
                handled = true
            } else if let key = press.key {
                inputHandler?.sendKeyEvent(
                    down: false,
                    keyCode: key.keyCode,
                    modifiers: key.modifierFlags
                )
                handled = true
            }
        }
        if !handled {
            super.pressesEnded(presses, with: event)
        }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        pressesEnded(presses, with: event)
    }

    // MARK: - Siri Remote Touch Surface

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard remoteMouseInputEnabled,
              activeRemoteTouch == nil,
              let touch = touches.first(where: isRemoteTouch)
        else {
            super.touchesBegan(touches, with: event)
            return
        }

        activeRemoteTouch = touch
        lastRemoteTouchLocation = touch.location(in: self)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard remoteMouseInputEnabled else {
            clearRemoteTouchTracking()
            super.touchesMoved(touches, with: event)
            return
        }
        guard let trackedTouch = activeRemoteTouch,
              touches.contains(where: { $0 === trackedTouch })
        else {
            super.touchesMoved(touches, with: event)
            return
        }

        let location = trackedTouch.location(in: self)
        let previous = lastRemoteTouchLocation ?? trackedTouch.previousLocation(in: self)
        lastRemoteTouchLocation = location
        forwardRemoteTouchDelta(from: previous, to: location)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let trackedTouch = activeRemoteTouch,
              touches.contains(where: { $0 === trackedTouch })
        else {
            super.touchesEnded(touches, with: event)
            return
        }

        activeRemoteTouch = nil
        lastRemoteTouchLocation = nil
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let trackedTouch = activeRemoteTouch,
              touches.contains(where: { $0 === trackedTouch })
        else {
            super.touchesCancelled(touches, with: event)
            return
        }

        activeRemoteTouch = nil
        lastRemoteTouchLocation = nil
    }

    private func isRemoteTouch(_ touch: UITouch) -> Bool {
        switch touch.type {
        case .indirect, .indirectPointer:
            true
        default:
            false
        }
    }

    private func forwardRemoteTouchDelta(from previous: CGPoint, to location: CGPoint) {
        let dx = (location.x - previous.x) * Self.remoteTouchSensitivity
        let dy = (location.y - previous.y) * Self.remoteTouchSensitivity
        let packetDX = Int16(clamping: Int(dx.rounded()))
        let packetDY = Int16(clamping: Int(dy.rounded()))
        guard packetDX != 0 || packetDY != 0 else { return }
        inputHandler?.sendMouseMove(dx: packetDX, dy: packetDY)
    }

    private var remoteMouseInputEnabled: Bool {
        !gamepadModeActive && !overlayVisible
    }

    private func clearRemoteTouchTracking() {
        activeRemoteTouch = nil
        lastRemoteTouchLocation = nil
    }

    private func cancelRemoteMouseTracking() {
        clearRemoteTouchTracking()
        if remoteSelectMouseDown {
            inputHandler?.sendMouseButton(down: false, button: 1)
            remoteSelectMouseDown = false
        }
    }
}

// MARK: - WebRTC Video Renderer

/// A real RTP timestamp can be zero at rollover. Native pictures have no RTP clock.
nonisolated struct VideoFrameInput {
    let frame: LKRTCVideoFrame
    let rtpTimestamp: UInt32?
    let arrivalTime: TimeInterval

    init(native buffer: CVPixelBuffer, uptime: UInt64 = DispatchTime.now().uptimeNanoseconds) {
        frame = LKRTCVideoFrame(buffer: LKRTCCVPixelBuffer(pixelBuffer: buffer), rotation: ._0, timeStampNs: Int64(uptime))
        rtpTimestamp = nil
        arrivalTime = Double(uptime) / 1_000_000_000
    }

    init(rtc frame: LKRTCVideoFrame) {
        self.frame = frame
        rtpTimestamp = UInt32(bitPattern: frame.timeStamp)
        arrivalTime = Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }
}

/// Implements LKRTCVideoRenderer to receive decoded WebRTC frames and feed them
/// to the display layer's background-safe AVSampleBufferVideoRenderer.
private final nonisolated class WebRTCFrameRenderer: NSObject, LKRTCVideoRenderer, @unchecked Sendable {
    private struct PendingFrame: @unchecked Sendable {
        let input: VideoFrameInput
        let trace: VideoFrameTrace?
    }

    private enum DrainAction {
        case idle
        case wait(TimeInterval)
        case process(PendingFrame, UInt64)
    }

    private struct State: @unchecked Sendable {
        var inspectionCache = DecodedVideoFormatInspectionCache()
        var decodedFormatSignature: VideoFormatSignature?
        var mailbox = LatestFrameMailbox<PendingFrame>()
        var drainSchedule = VideoRendererDrainSchedule()
        var isFlushing = false
        var generation: UInt64 = 0
        var metricsRequestInFlight = false
        var activeEnqueues = 0
        var flushPlan = VideoRendererFlushPlan()
        var pacer: AdaptiveFramePacer?
        var pacingSize: CGSize?
        var pendingDeadline: TimeInterval?
    }

    var sampleBufferRenderer: AVSampleBufferVideoRenderer?
    var onDecodedVideoFormatChanged: (@Sendable (DecodedVideoFormat) -> Void)?
    private let diagnostics: VideoPipelineDiagnostics
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let i420Converter = I420FrameConverter()
    private let renderQueue = DispatchQueue(
        label: "com.owenselles.CloudNow2.video-frame-renderer",
        qos: .userInteractive
    )

    var currentInspection: DecodedVideoFormatInspectionCache {
        state.withLock { $0.inspectionCache }
    }

    init(diagnostics: VideoPipelineDiagnostics) {
        self.diagnostics = diagnostics
    }

    func setSize(_: CGSize) {}

    func setAdaptiveFramePacing(_ enabled: Bool, frameRate: Int) {
        let pacer = enabled ? AdaptiveFramePacer(frameRate: frameRate) : nil
        let identifier = state.withLock { state -> UInt64? in
            guard state.pacer?.frameRate != pacer?.frameRate else { return nil }
            state.pacer = pacer
            state.pacingSize = nil
            state.pendingDeadline = nil
            state.generation &+= 1
            state.drainSchedule.finish()
            guard !state.isFlushing, state.mailbox.hasPending else { return nil }
            _ = state.drainSchedule.beginIfNeeded()
            return state.drainSchedule.identifier
        }
        if let identifier {
            scheduleDrain(identifier)
        }
    }

    func renderFrame(_ frame: LKRTCVideoFrame?) {
        guard let frame else { return }
        submit(VideoFrameInput(rtc: frame))
    }

    func submit(_ input: VideoFrameInput) {
        guard let sampleBufferRenderer else { return }
        let trace = diagnostics.beginFrame()

        if sampleBufferRenderer.status == .failed || sampleBufferRenderer.requiresFlushToResumeDecoding {
            recoverAfterFailure()
            diagnostics.recordDrop(trace)
            return
        }

        let pendingFrame = PendingFrame(input: input, trace: trace)
        let submission = state.withLock { state -> (PendingFrame?, UInt64?) in
            guard !state.isFlushing else { return (pendingFrame, nil) }
            if state.pacer?.observe(
                timestamp: input.rtpTimestamp,
                arrivalTime: input.arrivalTime
            ) == true {
                state.generation &+= 1
                state.pendingDeadline = nil
                state.drainSchedule.finish()
            }
            switch state.mailbox.store(pendingFrame) {
            case let .stored(replacing: replaced):
                let shouldSchedule = state.drainSchedule.beginIfNeeded()
                return (replaced, shouldSchedule ? state.drainSchedule.identifier : nil)
            case let .rejected(rejected):
                return (rejected, nil)
            }
        }
        if let dropped = submission.0 {
            diagnostics.recordDrop(dropped.trace)
        }
        if let identifier = submission.1 {
            scheduleDrain(identifier)
        }
    }

    private static var now: TimeInterval {
        Double(DispatchTime.now().uptimeNanoseconds) / 1_000_000_000
    }

    private func scheduleDrain(_ identifier: UInt64, deadline: TimeInterval? = nil) {
        let work: @Sendable () -> Void = { [weak self] in
            self?.drainPendingFrames(identifier: identifier)
        }
        if let deadline {
            renderQueue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: UInt64(deadline * 1_000_000_000)), execute: work)
        } else {
            renderQueue.async(execute: work)
        }
    }

    private func drainPendingFrames(identifier: UInt64) {
        while let sampleBufferRenderer {
            guard state.withLock({ $0.drainSchedule.isCurrent(identifier) }) else { return }
            if sampleBufferRenderer.status == .failed || sampleBufferRenderer.requiresFlushToResumeDecoding {
                recoverAfterFailure()
                return
            }
            switch nextDrainAction(identifier: identifier) {
            case .idle:
                return
            case let .wait(deadline):
                scheduleDrain(identifier, deadline: deadline)
                return
            case let .process(frame, generation):
                process(frame, generation: generation, renderer: sampleBufferRenderer)
            }
        }
        dropPendingFrame()
    }

    private func nextDrainAction(identifier: UInt64) -> DrainAction {
        state.withLock { state in
            guard state.drainSchedule.isCurrent(identifier) else { return .idle }
            guard !state.isFlushing, let pending = state.mailbox.take() else {
                state.drainSchedule.finish()
                return .idle
            }
            if var pacer = state.pacer {
                let size = CGSize(width: Int(pending.input.frame.width), height: Int(pending.input.frame.height))
                if state.pacingSize != size {
                    pacer.reset()
                    state.pacingSize = size
                    state.pendingDeadline = nil
                }
                let now = Self.now
                let timestamp = pending.input.rtpTimestamp
                let deadline = state.pendingDeadline ?? pacer.deadline(
                    timestamp: timestamp, arrivalTime: pending.input.arrivalTime, now: now
                )
                if deadline > now {
                    // Keep this deadline when newer arrivals replace the mailbox, avoiding starvation.
                    state.pendingDeadline = deadline
                    state.pacer = pacer
                    _ = state.mailbox.storeIfEmpty(pending)
                    return .wait(deadline)
                }
                pacer.didSubmit(timestamp: timestamp, deadline: deadline)
                state.pacer = pacer
                state.pendingDeadline = nil
            }
            return .process(pending, state.generation)
        }
    }

    private func process(
        _ pendingFrame: PendingFrame,
        generation renderGeneration: UInt64,
        renderer sampleBufferRenderer: AVSampleBufferVideoRenderer
    ) {
        let frame = pendingFrame.input.frame
        let trace = pendingFrame.trace

        // Hardware-decoded H.264/H.265/AV1 frames arrive as CVPixelBuffer (NV12/420v).
        // H.265/HDR/AV1 can fall back to software decoding (LKRTCI420Buffer) on some
        // hardware — convert to a planar CVPixelBuffer so the display layer can render it.
        let cvBuf: CVPixelBuffer
        let decoderPath: VideoDecoderPath
        if let hwBuf = frame.buffer as? LKRTCCVPixelBuffer {
            cvBuf = hwBuf.pixelBuffer
            decoderPath = .hardware
        } else if let i420 = frame.buffer as? LKRTCI420Buffer {
            let conversionStart = diagnostics.beginConversion(trace)
            guard let converted = i420Converter.convert(i420) else {
                diagnostics.cancelConversion(trace)
                diagnostics.recordDrop(trace)
                return
            }
            diagnostics.endConversion(trace, startedAt: conversionStart)
            cvBuf = converted
            decoderPath = .softwareI420
        } else {
            videoLog.warning("[WebRTCFrameRenderer] Unhandled frame type: \(String(describing: type(of: frame.buffer)), privacy: .public)")
            diagnostics.recordDrop(trace)
            return
        }

        var inspectionCache = state.withLock { $0.inspectionCache }
        guard let inspection = inspectionCache.resolve(
            pixelBuffer: cvBuf,
            decoderPath: decoderPath
        ) else {
            diagnostics.recordDrop(trace)
            return
        }
        let updatedInspectionCache = inspectionCache
        let decodedSignature = DecodedVideoFormatInspector.signature(for: inspection.format)
        let cacheCommit = state.withLock { state -> (Bool, Bool) in
            guard !state.isFlushing, state.generation == renderGeneration else {
                return (false, false)
            }
            state.inspectionCache = updatedInspectionCache
            guard state.decodedFormatSignature != decodedSignature else { return (true, false) }
            if state.decodedFormatSignature != nil {
                state.pacer?.reset()
            }
            state.decodedFormatSignature = decodedSignature
            return (true, true)
        }
        guard cacheCommit.0 else {
            diagnostics.recordDrop(trace)
            return
        }
        if cacheCommit.1 {
            diagnostics.updateDecodedVideoFormat(inspection.format)
            onDecodedVideoFormatChanged?(inspection.format)
        }

        let sampleCreationStart = diagnostics.beginSampleCreation(trace)

        // DisplayImmediately makes the timestamp irrelevant and replaces queued stale images.
        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        CMSampleBufferCreateForImageBuffer(
            allocator: nil,
            imageBuffer: cvBuf,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: inspection.formatDescription,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        )
        guard let sampleBuffer else {
            diagnostics.endSampleCreation(trace, startedAt: sampleCreationStart)
            diagnostics.recordDrop(trace)
            return
        }
        markForImmediatePresentation(sampleBuffer)
        diagnostics.endSampleCreation(trace, startedAt: sampleCreationStart)

        // This is a real-time producer. AVFoundation documents readiness as a
        // backpressure hint; waiting for its callback can permanently stall a
        // live stream on tvOS, while enqueueing remains safe.
        if !sampleBufferRenderer.isReadyForMoreMediaData {
            diagnostics.recordBackpressure()
        }
        let didBeginEnqueue = state.withLock { state -> Bool in
            guard !state.isFlushing, state.generation == renderGeneration else { return false }
            state.activeEnqueues += 1
            return true
        }
        guard didBeginEnqueue else {
            diagnostics.recordDrop(trace)
            return
        }

        sampleBufferRenderer.enqueue(sampleBuffer)
        let pendingFlush = state.withLock { state -> VideoRendererFlushRequest? in
            state.activeEnqueues -= 1
            guard state.activeEnqueues == 0 else { return nil }
            return state.flushPlan.activatePendingAfterEnqueuesDrain()
        }
        diagnostics.recordEnqueue(trace)
        if let pendingFlush {
            performFlush(pendingFlush)
        }
    }

    func reset(preservingDisplayedImage: Bool) {
        flush(preservingDisplayedImage: preservingDisplayedImage, recordFailure: false)
    }

    func teardown() {
        let result = state.withLock { state -> (VideoRendererFlushRequest?, PendingFrame?) in
            guard !state.mailbox.isTerminated else { return (nil, nil) }
            state.generation &+= 1
            state.isFlushing = true
            state.inspectionCache.reset()
            state.decodedFormatSignature = nil
            state.drainSchedule.finish()
            state.pacer?.reset()
            state.pendingDeadline = nil
            state.pacingSize = nil
            let request = VideoRendererFlushRequest(
                generation: state.generation,
                removeDisplayedImage: true
            )
            let requestToRun = state.flushPlan.upgradeToTerminal(
                request,
                activeEnqueues: state.activeEnqueues
            )
            return (requestToRun, state.mailbox.teardown())
        }
        if let dropped = result.1 {
            diagnostics.recordDrop(dropped.trace)
        }
        if let requestToRun = result.0 {
            performFlush(requestToRun)
        }
    }

    func recoverAfterFailure() {
        flush(preservingDisplayedImage: true, recordFailure: true)
    }

    func recoverIfRequired() {
        guard let sampleBufferRenderer,
              sampleBufferRenderer.status == .failed || sampleBufferRenderer.requiresFlushToResumeDecoding
        else {
            return
        }
        recoverAfterFailure()
    }

    func capturePerformanceMetrics(completion: @escaping @Sendable () -> Void) {
        guard let sampleBufferRenderer else {
            completion()
            return
        }
        let shouldRequest = state.withLock { state -> Bool in
            guard !state.metricsRequestInFlight else { return false }
            state.metricsRequestInFlight = true
            return true
        }
        guard shouldRequest else {
            return
        }
        sampleBufferRenderer.loadVideoPerformanceMetrics { [weak self, weak diagnostics] metrics in
            if let metrics {
                diagnostics?.updateAVMetrics(
                    totalFrames: metrics.totalNumberOfFrames,
                    droppedFrames: metrics.numberOfDroppedFrames,
                    corruptedFrames: metrics.numberOfCorruptedFrames,
                    accumulatedFrameDelaySeconds: metrics.totalAccumulatedFrameDelay
                )
            }
            self?.state.withLock { $0.metricsRequestInFlight = false }
            completion()
        }
    }

    private func flush(preservingDisplayedImage: Bool, recordFailure: Bool) {
        guard sampleBufferRenderer != nil else { return }
        let result = state.withLock { state -> (Bool, VideoRendererFlushRequest?, PendingFrame?) in
            guard !state.isFlushing, !state.mailbox.isTerminated else {
                return (false, nil, nil)
            }
            state.isFlushing = true
            state.generation &+= 1
            state.inspectionCache.reset()
            state.decodedFormatSignature = nil
            state.drainSchedule.finish()
            state.pacer?.reset()
            state.pendingDeadline = nil
            state.pacingSize = nil
            let dropped = state.mailbox.flush()
            let request = VideoRendererFlushRequest(
                generation: state.generation,
                removeDisplayedImage: !preservingDisplayedImage
            )
            let requestToRun = state.flushPlan.begin(
                request,
                activeEnqueues: state.activeEnqueues
            )
            return (true, requestToRun, dropped)
        }
        guard result.0 else { return }

        if let dropped = result.2 {
            diagnostics.recordDrop(dropped.trace)
        }

        if recordFailure {
            diagnostics.recordRendererFailure()
        }
        if let requestToRun = result.1 {
            performFlush(requestToRun)
        }
    }

    private func performFlush(_ request: VideoRendererFlushRequest) {
        guard let sampleBufferRenderer else {
            if let followUp = completeFlush(request) {
                performFlush(followUp)
            }
            return
        }
        sampleBufferRenderer.flush(removingDisplayedImage: request.removeDisplayedImage) { [weak self] in
            guard let self else { return }
            let followUp = completeFlush(request)
            diagnostics.recordRendererFlush()
            if let followUp {
                performFlush(followUp)
            }
        }
    }

    private func completeFlush(_ request: VideoRendererFlushRequest) -> VideoRendererFlushRequest? {
        state.withLock { state -> VideoRendererFlushRequest? in
            switch state.flushPlan.complete(request) {
            case .ignored:
                return nil
            case .finished:
                state.isFlushing = false
                return nil
            case let .followUp(followUp):
                return followUp
            }
        }
    }

    private func dropPendingFrame() {
        let dropped = state.withLock { state -> PendingFrame? in
            state.drainSchedule.finish()
            return state.mailbox.flush()
        }
        if let dropped {
            diagnostics.recordDrop(dropped.trace)
        }
    }

    private func markForImmediatePresentation(_ sampleBuffer: CMSampleBuffer) {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer,
            createIfNecessary: true
        ), CFArrayGetCount(attachments) > 0 else { return }

        let dictionary = unsafeBitCast(
            CFArrayGetValueAtIndex(attachments, 0),
            to: CFMutableDictionary.self
        )
        CFDictionarySetValue(
            dictionary,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
    }
}

// MARK: - Streaming View Controller

import GameController

/// GCEventViewController subclass whose view IS the VideoSurfaceView.
/// controllerUserInteractionEnabled is toggled dynamically: false during streaming
/// (prevents O/Circle → system back) and true when the pause overlay is open
/// (allows D-pad to navigate SwiftUI overlay buttons via the focus engine).
final class StreamingViewController: GCEventViewController {
    let videoSurface = VideoSurfaceView()

    override func loadView() {
        controllerUserInteractionEnabled = false
        view = videoSurface
    }
}

// MARK: - SwiftUI Wrapper

import SwiftUI

struct VideoSurfaceViewRepresentable: UIViewControllerRepresentable {
    let streamController: GFNStreamController
    var showOverlay: Bool = false

    func makeUIViewController(context _: Context) -> StreamingViewController {
        let vc = StreamingViewController()
        streamController.bindVideoView(vc.videoSurface)
        return vc
    }

    func updateUIViewController(_ vc: StreamingViewController, context _: Context) {
        vc.videoSurface.videoTrack = streamController.videoTrack
        // Route controller input to the GameController layer during gameplay so the
        // overlay trigger button can be sampled. Switch to the responder chain only
        // while the overlay is visible so SwiftUI focus navigation works there.
        let wasShowingOverlay = vc.videoSurface.overlayVisible
        vc.controllerUserInteractionEnabled = showOverlay
        vc.videoSurface.overlayVisible = showOverlay
        if wasShowingOverlay, !showOverlay, vc.videoSurface.window != nil {
            vc.videoSurface.becomeFirstResponder()
        }
    }

    static func dismantleUIViewController(_ vc: StreamingViewController, coordinator _: ()) {
        vc.videoSurface.prepareForDismantle()
    }
}
