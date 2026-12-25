import CoreVideo
import Foundation
import Observation
import os

/// Mutations complete before cancellation reconciles their result. Only an explicit queue rejection,
/// an acknowledged dequeue before start, or a scoped terminal VM observation releases the lease.
@MainActor
@Observable
final class BoosteroidPlayer: Identifiable {
    enum Stage: Equatable {
        case allocating, queued(Int?), connecting, rejoining, playing, ending, cleanupRequired, failed, ended
    }

    enum RecoveryAction { case rejoin, end }
    struct RecoveryTarget: Equatable {
        let sessionID: String
        let action: RecoveryAction
    }

    private enum EndIntent { case check, discover, endAndSwitch, endTarget(String), cancelAccountQueue }
    private enum Ownership { case local, queue, restoredQueue, starting, allocated(BoosteroidAllocation.Start) }
    let id = UUID()
    let mode: BoosteroidMode
    private let qualityDefaults: UserDefaults
    private(set) var bitrate: BoosteroidBitrate
    private(set) var requestedSize: BoosteroidMode
    private(set) var receivedBitsPerSecond: Int?
    private(set) var roundTripMilliseconds: Int?
    let recoveryGameLabel: String
    private(set) var recoveryTarget: RecoveryTarget?
    private let cleanupTimeout: Duration
    private let queueSilenceTimeout: Duration
    private let waitForActivityExpiry: @MainActor (ContinuousClock.Instant) async throws -> Void
    private let waitForFrameProgress: @MainActor () async throws -> Void
    private(set) var startupProgress: Int?
    private let recoveryOnly: Bool
    private(set) var stage = Stage.allocating
    private(set) var desktopControls = false
    private(set) var keyboardButtonSymbol: String?
    private(set) var enteringText = false
    struct ActivityPrompt: Identifiable {
        let id = UUID()
        let deadline: ContinuousClock.Instant
        let displayInterval: ClosedRange<Date>

        init(minutes: Int) {
            let seconds = minutes * 60
            deadline = .now + .seconds(seconds)
            let now = Date.now
            displayInterval = now ... now.addingTimeInterval(TimeInterval(seconds))
        }
    }

    @ObservationIgnored private var activityExpiry: Task<Void, Never>?
    private(set) var activityPrompt: ActivityPrompt? {
        didSet { native?.setOverlay(hasLocalControls) }
    }

    var hasLocalControls: Bool {
        overlay || activityPrompt != nil
    }

    private func requestActivity(minutes: Int, connectionID: UUID) {
        guard connectionID == self.connectionID, !ending, activityPrompt == nil else { return }
        let prompt = ActivityPrompt(minutes: minutes)
        activityPrompt = prompt
        activityExpiry = Task { [weak self, waitForActivityExpiry] in
            do {
                try await waitForActivityExpiry(prompt.deadline)
                self?.dismissActivity(prompt)
            } catch {}
        }
    }

    func dismissActivity(_ prompt: ActivityPrompt) {
        guard activityPrompt?.id == prompt.id else { return }
        activityExpiry?.cancel()
        activityExpiry = nil
        activityPrompt = nil
    }

    func keepPlaying(_ prompt: ActivityPrompt) {
        guard activityPrompt?.id == prompt.id else { return }
        if !ending, prompt.deadline > .now {
            native?.confirmActivity()
        }
        dismissActivity(prompt)
    }

    var overlay = false {
        didSet { native?.setOverlay(hasLocalControls) }
    }

    func toggleMenu() {
        guard activityPrompt == nil, native?.isSendingText != true else { return }
        if enteringText {
            enteringText = false
        } else {
            overlay.toggle()
        }
    }

    func switchInputMode() {
        guard stage == .playing else { return }
        desktopControls.toggle()
        native?.setDesktop(desktopControls)
        overlay = false
    }

    func openKeyboard() {
        guard stage == .playing else { return }
        overlay = true
        enteringText = true
    }

    func closeKeyboard(resume: Bool) {
        enteringText = false
        overlay = !resume
    }

    func submitText(_ text: String, completion: @escaping @MainActor @Sendable (ControllerTextEntrySubmissionResult) -> Void) {
        guard let native, enteringText, stage == .playing else { completion(.sendFailed); return }
        native.sendText(text, completion: completion)
    }

    func sendEditingKey(_ key: ControllerTextEditingKey, completion: @escaping @MainActor @Sendable (ControllerTextEntrySubmissionResult) -> Void) {
        guard let native, enteringText, stage == .playing else { completion(.sendFailed); return }
        native.sendEditingKey(key, completion: completion)
    }

    var stats = StreamStatsMode.off {
        didSet {
            if (stats == .off) != (oldValue == .off) {
                updateDiagnostics()
            }
        }
    }

    private(set) var presentedFPS: Int?
    private(set) var activeCodec: BoosteroidVideoCodec?
    private(set) var decodedAudioRate: Double?
    @ObservationIgnored private weak var surface: VideoSurfaceView?
    @ObservationIgnored private var diagnostics: Task<Void, Never>?
    private var diagnosticsID = UUID()
    private var lastMetricsSample = 0
    private var lastMetricsTime: TimeInterval?
    private(set) var decodedFormat: DecodedVideoFormat?
    typealias RenewTokens = @MainActor (BoosteroidTokens) async throws -> BoosteroidTokens
    private var renewTokens: RenewTokens?
    private var allocation: BoosteroidAllocation
    private let coordinator: CloudSessionCoordinator
    private let persistence: AppPersistenceStore
    private var lease: CloudServerSessionLease?
    private var peer: CloudLocalPeerLease?
    private var ownership = Ownership.local
    private var nextEndIntent: (id: UUID, intent: EndIntent)?
    private var rejoinID: UUID?
    struct GatewayPrompt: Identifiable {
        let id = UUID()
        let interval: ClosedRange<Date>
        fileprivate let decision = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))

        init() {
            let now = Date.now
            interval = now ... now.addingTimeInterval(20)
        }
    }

    private typealias GatewayPlan = BoosteroidAllocation.GatewayPlan
    private(set) var gatewayPrompt: GatewayPrompt?
    @ObservationIgnored private var gatewayTask: Task<Void, Never>?
    private var remainingGateways: [URL] = []
    private var retriedLostConnection = false
    private var secondaryTier: GatewayPlan?
    private let waitForGatewayChoice: @MainActor () async throws -> Void
    private var connectionID = UUID()
    private let makeFlow: @Sendable (String, UInt16) throws -> any BoosteroidMediaFlow
    private let makeSocket: @Sendable (URL) -> any BoosteroidControlSocket
    private var queue: (any BoosteroidControlSocket)?
    private var control: (any BoosteroidControlSocket)?
    private var native: BoosteroidNativeTransport?
    private var setup: BoosteroidPendingWork?
    private var reader: Task<Void, Never>?
    private var mediaDrain: BoosteroidPendingWork?
    private var watchdog: Task<Void, Never>?
    private var ending = false
    private var started = false
    private var wroteJournal = false
    private var previousSessionID: String?
    private var observedStartBaseline = false
    private var startSubmittedAt: Date?
    private var operation = "active-sessions"
    private(set) var launchDiagnostic: String?
    private(set) var endDiagnostic: String?
    private(set) var cleanupOperation: String?

    func ownsRecovery(accountID: String, gameID: Int, coordinator: CloudSessionCoordinator) -> Bool {
        allocation.accountID == accountID && allocation.gameID == gameID
            && lease != nil && lease?.id == coordinator.serverSession?.id
    }

    func updateRecoveryTokens(_ tokens: BoosteroidTokens, renew: @escaping RenewTokens) {
        guard stage == .cleanupRequired else { return }
        allocation.tokens = tokens
        renewTokens = renew
    }

    init(allocation: BoosteroidAllocation, coordinator: CloudSessionCoordinator, persistence: AppPersistenceStore, mode: BoosteroidMode, gameName: String? = nil, recoveryOnly: Bool = false, queueSilenceTimeout: Duration = .seconds(30), renewTokens: RenewTokens? = nil,
         cleanupTimeout: Duration = .seconds(20), waitForFrameProgress: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(30)) },
         waitForGatewayChoice: @escaping @MainActor () async throws -> Void = { try await Task.sleep(for: .seconds(20)) },
         waitForActivityExpiry: @escaping @MainActor (ContinuousClock.Instant) async throws -> Void = { try await Task.sleep(until: $0, clock: .continuous) },
         qualityDefaults: UserDefaults = .standard,
         makeSocket: @escaping @Sendable (URL) -> any BoosteroidControlSocket = { BoosteroidSocket(url: $0) },
         makeFlow: @escaping @Sendable (String, UInt16) throws -> any BoosteroidMediaFlow = { try BoosteroidDatagramFlow(host: $0, port: $1) })
    {
        self.cleanupTimeout = cleanupTimeout
        self.waitForActivityExpiry = waitForActivityExpiry
        self.waitForGatewayChoice = waitForGatewayChoice
        self.waitForFrameProgress = waitForFrameProgress
        self.makeFlow = makeFlow
        self.makeSocket = makeSocket
        self.allocation = allocation
        self.coordinator = coordinator
        self.persistence = persistence
        self.mode = mode
        self.qualityDefaults = qualityDefaults
        requestedSize = mode
        bitrate = BoosteroidBitrate(qualityDefaults.integer(forKey: BoosteroidBitrate.preferenceKey))
        recoveryGameLabel = gameName ?? "#\(allocation.gameID)"
        self.renewTokens = renewTokens
        self.queueSilenceTimeout = queueSilenceTimeout
        self.recoveryOnly = recoveryOnly
    }

    /// Retry only observational operations. Enqueue, start, dequeue and native End each retain their own ownership rules.
    private func read<Value>(_ request: (BoosteroidAllocation) async throws -> Value) async throws -> Value {
        let original = allocation
        do { return try await request(original) } catch let BoosteroidError.status(401, code) {
            guard let renewTokens else { throw BoosteroidError.status(401, code: code) }
            allocation.tokens = try await renewTokens(original.tokens)
            return try await request(allocation)
        }
    }

    func begin(surface: VideoSurfaceView) {
        self.surface = surface
        surface.setAdaptiveFramePacing(true, frameRate: 60)
        surface.menuPressHandler = { [weak self] in self?.toggleMenu() }
        surface.onDecodedVideoFormatChanged = { [weak self] format in
            Task { @MainActor in self?.decodedFormat = format }
        }
        guard !started else { return }
        started = true
        let sink = surface.nativeFrameSink()
        do {
            let actions = CloudServerSessionActions(
                recoveryOwner: self,
                endForSwitch: { [self] in await reconcile(forProviderSwitch: true) },
                end: { [self] in await reconcile() }
            )
            lease = try coordinator.reserveServerSession(provider: .boosteroid, serverSessionID: id.uuidString, actions: actions)
        } catch { launchDiagnostic = L10n.text("cloud_session_in_use"); stage = .failed; return }
        setup = BoosteroidPendingWork { [self] in
            defer {
                setup = nil
                if stage == .cleanupRequired {
                    ending = false
                }
            }
            do {
                if var recorded = await persistence.boosteroidSession(accountID: allocation.accountID) {
                    guard recorded.appID == allocation.gameID else { throw BoosteroidError.invalidResponse }
                    wroteJournal = true
                    if recorded.awaitingStart || recorded.sessionID != nil {
                        startSubmittedAt = recorded.startSubmittedAt ?? Date()
                        if recorded.startSubmittedAt == nil {
                            recorded.startSubmittedAt = startSubmittedAt
                            await persistence.saveBoosteroidSession(recorded, accountID: allocation.accountID)
                        }
                    }
                    guard let sessionID = recorded.sessionID, BoosteroidAllocation.usableIdentifier(sessionID) else {
                        previousSessionID = recorded.previousSessionID
                        observedStartBaseline = recorded.observedStartBaseline == true
                        ownership = recorded.awaitingStart || recorded.sessionID != nil ? .starting : .restoredQueue
                        stage = .cleanupRequired
                        return
                    }
                    let start = BoosteroidAllocation.Start(sessionId: sessionID, gateways: nil)
                    ownership = .allocated(start)
                    if let lease {
                        self.lease = try coordinator.bindServerSession(lease, to: start.sessionId)
                    }
                    guard !ending else { return }
                    if recoveryOnly {
                        stage = .cleanupRequired; return
                    }
                    try await connect(start: start, sink: sink)
                    return
                }
                if recoveryOnly {
                    if let lease {
                        coordinator.endServerSession(lease)
                    }
                    lease = nil
                    stage = .ended
                    return
                }
                guard try await read({ try await $0.activeCount() }) == 0, !ending else { throw BoosteroidError.invalidResponse }
                operation = "queue/socket"
                let socket = makeSocket(allocation.queueURL)
                queue = socket
                defer {
                    if !ending || Task.isCancelled, case .queue = ownership {
                        ownership = .restoredQueue
                    }
                    socket.close()
                    queue = nil
                }
                try await socket.open()
                guard !ending else { return }
                wroteJournal = true
                await persistence.saveBoosteroidSession(.init(appID: allocation.gameID, sessionID: nil), accountID: allocation.accountID)
                guard !ending else { return }
                ownership = .queue
                let token: String?
                do {
                    operation = "enqueue"
                    try await allocation.enqueue()
                    guard !ending else { return }
                    stage = .queued(nil)
                    operation = "queue/admission"
                    token = try await admit(socket)
                } catch BoosteroidError.status(400, code: 340_006) {
                    ownership = .local
                    guard !ending else { return }
                    operation = "possibility"
                    try await read { try await $0.eligibleForLegacyStart() }
                    token = nil
                } catch let BoosteroidError.status(status, code) where (400 ... 499).contains(status) {
                    ownership = .local
                    throw BoosteroidError.status(status, code: code)
                }
                guard !ending else { return }
                do {
                    previousSessionID = try await read { try await $0.lastSession() }?.sessionId
                    observedStartBaseline = true
                } catch { observedStartBaseline = false }
                guard !ending else { return }
                // Once start is submitted a lost response may still have created a VM.
                startSubmittedAt = Date()
                await persistence.saveBoosteroidSession(.init(appID: allocation.gameID, sessionID: nil, awaitingStart: true, previousSessionID: previousSessionID, observedStartBaseline: observedStartBaseline, startSubmittedAt: startSubmittedAt), accountID: allocation.accountID)
                guard !ending else { return }
                ownership = .starting
                stage = .connecting
                operation = token == nil ? "start/v1" : "start/v2"
                let start: BoosteroidAllocation.Start
                do {
                    start = try await allocation.start(token: token)
                } catch let BoosteroidError.status(status, code) where [400, 401, 403, 404, 422].contains(status) {
                    // A rejected start has no returned VM. An admitted V2 ticket may still need withdrawal.
                    ownership = token == nil ? .local : .queue
                    if token != nil {
                        await persistence.saveBoosteroidSession(.init(appID: allocation.gameID, sessionID: nil), accountID: allocation.accountID)
                        if !ending {
                            // Dequeue is account-wide. Cancel may join this work before we know its outcome.
                            ownership = .restoredQueue
                            do {
                                try await withdrawQueue()
                                ownership = .local
                            } catch { endDiagnostic = BoosteroidError.diagnostic("dequeue", error) }
                        }
                    }
                    throw BoosteroidError.status(status, code: code)
                }
                ownership = .allocated(start)
                await persistence.saveBoosteroidSession(.init(appID: allocation.gameID, sessionID: start.sessionId, startSubmittedAt: startSubmittedAt), accountID: allocation.accountID)
                guard !ending, let lease else { return }
                self.lease = try coordinator.bindServerSession(lease, to: start.sessionId)
                try await connect(start: start, sink: sink)
            } catch {
                launchDiagnostic = BoosteroidError.diagnostic(operation, error)
                guard !ending else { return }
                if case .local = ownership {
                    if wroteJournal {
                        await persistence.saveBoosteroidSession(nil, accountID: allocation.accountID)
                    }
                    if let lease {
                        coordinator.endServerSession(lease)
                    }
                    lease = nil
                    stage = .failed
                } else {
                    stage = .cleanupRequired
                }
            }
        }
    }

    private func admit(_ socket: any BoosteroidControlSocket) async throws -> String {
        var deadline = ContinuousClock.now + queueSilenceTimeout
        let timeout = Task {
            while !Task.isCancelled {
                try await Task.sleep(until: deadline, clock: .continuous)
                if deadline <= .now {
                    if !ending, case .queue = ownership {
                        ownership = .restoredQueue
                    }
                    socket.close()
                    return
                }
            }
        }
        defer { timeout.cancel() }
        while !ending {
            let data: Data
            do { data = try await socket.receive() } catch {
                if ContinuousClock.now >= deadline {
                    throw URLError(.timedOut)
                }
                throw error
            }
            guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
            switch try BoosteroidQueueEvent(data: data, gameID: allocation.gameID) {
            case let .waiting(position):
                deadline = .now + queueSilenceTimeout
                stage = .queued(position)
            case let .admitted(token): return token
            case .removed:
                ownership = .local
                throw BoosteroidError.expired
            case .unrelated: break
            }
        }
        throw CancellationError()
    }

    private func connect(start: BoosteroidAllocation.Start, sink: @escaping @Sendable (CVPixelBuffer) -> Void) async throws {
        operation = "details/gateway"
        let deadline = ContinuousClock.now + .seconds(30)
        let plan: GatewayPlan
        while true {
            guard !ending else { return }
            do {
                plan = try await read { try await $0.gatewayPlan(for: start, width: mode.width, height: mode.height) }
                break
            } catch BoosteroidError.detailsPending where deadline > .now {
                try await Task.sleep(for: .seconds(1))
            } catch let BoosteroidError.status(status, _) where (status == 404 || status == 409 || status >= 500) && deadline > .now {
                try await Task.sleep(for: .seconds(1))
            }
        }
        guard !ending else { return }
        try Task.checkCancellation()
        if stage != .rejoining {
            stage = .connecting
        }
        selectGateway(plan: plan, sink: sink)
    }

    func connectAlternate(_ prompt: GatewayPrompt) {
        guard prompt.id == gatewayPrompt?.id, !ending else { return }
        prompt.decision.continuation.yield()
        prompt.decision.continuation.finish()
    }

    func endAtGatewayPrompt(_ prompt: GatewayPrompt) async {
        guard prompt.id == gatewayPrompt?.id, !ending else { return }
        cancelGatewaySelection()
        await requestEnd(.discover)
    }

    private func confirmAlternate() async throws {
        let prompt = GatewayPrompt()
        gatewayPrompt = prompt
        let timer = Task { [waitForGatewayChoice] in
            try await waitForGatewayChoice()
            try Task.checkCancellation()
            prompt.decision.continuation.yield()
        }
        defer {
            timer.cancel()
            prompt.decision.continuation.finish()
            if gatewayPrompt?.id == prompt.id {
                gatewayPrompt = nil
            }
        }
        for await _ in prompt.decision.stream {
            try Task.checkCancellation()
            return
        }
        throw CancellationError()
    }

    private func cancelGatewaySelection() {
        gatewayTask?.cancel()
        gatewayTask = nil
        gatewayPrompt?.decision.continuation.finish()
        gatewayPrompt = nil
        remainingGateways = []
        secondaryTier = nil
    }

    /// Probe only service-issued routes for this lease. No queue or start writes on failover.
    private func selectGateway(plan: GatewayPlan? = nil, sink: @escaping @Sendable (CVPixelBuffer) -> Void) {
        let attempt = UUID()
        connectionID = attempt
        gatewayTask = Task { [self] in
            do {
                try Task.checkCancellation()
                if let mediaDrain {
                    try await withBoosteroidTimeout(cleanupTimeout) { try await mediaDrain.wait() }
                    try Task.checkCancellation()
                    self.mediaDrain = nil
                }
                if let plan {
                    let priority = !plan.priority.isEmpty
                    let ranked = try await allocation.rankedGateways(plan, priority: priority)
                    try Task.checkCancellation()
                    remainingGateways = ranked
                    secondaryTier = priority && !plan.secondary.isEmpty ? plan : nil
                }
                if remainingGateways.isEmpty, let secondaryTier {
                    self.secondaryTier = nil
                    try await confirmAlternate()
                    let ranked = try await allocation.rankedGateways(secondaryTier, priority: false)
                    try Task.checkCancellation()
                    remainingGateways = ranked
                }
                guard connectionID == attempt, !ending, awaitingFirstFrame else { return }
                guard !remainingGateways.isEmpty else { throw URLError(.cannotConnectToHost) }
                let url = remainingGateways.removeFirst()
                try openGateway(url, sink: sink)
                gatewayTask = nil
            } catch {
                guard !Task.isCancelled, connectionID == attempt, !ending else { return }
                launchDiagnostic = BoosteroidError.diagnostic("details/gateway", error)
                stage = .cleanupRequired
                releaseMedia()
            }
        }
    }

    private func openGateway(_ url: URL, sink: @escaping @Sendable (CVPixelBuffer) -> Void) throws {
        operation = "native/socket"
        peer = try coordinator.attachLocalPeer(for: .boosteroid)
        let socket = makeSocket(url)
        control = socket
        let connectionID = UUID()
        self.connectionID = connectionID
        let quality = BoosteroidSessionQuality(mode: mode, defaults: qualityDefaults)
        bitrate = quality.bitrate
        let native = BoosteroidNativeTransport(socket: socket, mode: mode, present: sink, menu: { [weak self] in self?.toggleMenu() },
                                               ready: { [weak self] in
                                                   guard let self, self.connectionID == connectionID, !ending, awaitingFirstFrame else { return }
                                                   startupProgress = nil
                                                   remainingGateways = []
                                                   secondaryTier = nil
                                                   stage = .playing
                                                   if requestedSize != mode {
                                                       self.native?.requestSize(requestedSize)
                                                   }
                                                   monitorPlayback(connectionID: connectionID)
                                               }, failure: { [weak self] error in self?.mediaFailed(error, connectionID: connectionID) }, keyboard: { [weak self] in self?.openKeyboard() },
                                               keyboardSymbolChanged: { [weak self] symbol in
                                                   guard let self, self.connectionID == connectionID else { return }
                                                   keyboardButtonSymbol = symbol
                                               }, startupProgress: { [weak self] percent in self?.receivedProgress(percent, connectionID: connectionID) },
                                               activityRequested: { [weak self] in self?.requestActivity(minutes: $0, connectionID: connectionID) }, quality: quality, makeFlow: makeFlow)
        self.native = native
        reader = Task {
            do { try await native.run() } catch { mediaFailed(error, connectionID: connectionID) }
        }
        armFrameWatchdog(connectionID: connectionID)
    }

    private func monitorPlayback(connectionID: UUID) {
        watchdog?.cancel()
        watchdog = Task { [weak self, waitForFrameProgress] in
            while !Task.isCancelled {
                let previous = self?.native?.lastPresentedFrame
                do { try await waitForFrameProgress(); try Task.checkCancellation() } catch { return }
                guard let self, self.connectionID == connectionID, stage == .playing else { return }
                if native?.lastPresentedFrame == previous {
                    mediaFailed(URLError(.timedOut), connectionID: connectionID)
                    return
                }
            }
        }
    }

    private func receivedProgress(_ percent: Int, connectionID: UUID) {
        guard connectionID == self.connectionID, awaitingFirstFrame, !ending, percent > (startupProgress ?? -1) else { return }
        startupProgress = percent
        if percent > 0 {
            armFrameWatchdog(connectionID: connectionID)
        }
    }

    private func armFrameWatchdog(connectionID: UUID) {
        watchdog?.cancel()
        watchdog = Task { [weak self, waitForFrameProgress] in
            do {
                try await waitForFrameProgress()
                try Task.checkCancellation()
                guard let self, awaitingFirstFrame else { return }
                mediaFailed(URLError(.timedOut), connectionID: connectionID)
            } catch {}
        }
    }

    private func mediaFailed(_ error: Error, connectionID: UUID) {
        guard self.connectionID == connectionID, !ending, awaitingFirstFrame || stage == .playing else { return }
        if awaitingFirstFrame, startupProgress == nil, (error as? URLError)?.code != .timedOut,
           !remainingGateways.isEmpty || secondaryTier != nil, let surface
        {
            let reason = BoosteroidError.diagnostic("startup", error)
            Logger(subsystem: "com.owenselles.CloudNow2", category: "BoosteroidGateway").debug("failover=\(reason, privacy: .public)")
            releaseMedia(keepingRoutes: true)
            selectGateway(sink: surface.nativeFrameSink())
            return
        }
        // Only a dropped control connection may trigger automatic reattachment.
        // Never reinterpret a remote termination or a save-loading timeout as a route change.
        if stage == .playing, !retriedLostConnection, (error as? URLError)?.code == .networkConnectionLost,
           case let .allocated(start) = ownership
        {
            retriedLostConnection = true
            stage = .cleanupRequired
            releaseMedia()
            rejoin(expectedSessionID: start.sessionId, automatic: true)
            return
        }
        let operation: String = if stage == .playing, let report = native?.reception, report.decoded == 0 {
            report.silence >= .seconds(1) ? "native/video-udp" : "native/video-decoder"
        } else {
            stage == .playing ? "native/stream" : "native/first-frame"
        }
        launchDiagnostic = BoosteroidError.diagnostic(operation, error)
        stage = .cleanupRequired
        releaseMedia()
    }

    private func updateDiagnostics() {
        diagnostics?.cancel()
        diagnostics = nil
        diagnosticsID = UUID()
        lastMetricsTime = nil
        lastMetricsSample = 0
        presentedFPS = nil
        receivedBitsPerSecond = nil
        roundTripMilliseconds = nil
        surface?.setDiagnosticsEnabled(stats != .off)
        guard stats != .off else { return }
        let id = diagnosticsID
        diagnostics = Task { [weak self] in
            while !Task.isCancelled {
                self?.surface?.captureDiagnostics { [weak self] snapshot in
                    Task { @MainActor in self?.record(snapshot, id: id) }
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func record(_ sample: VideoPipelineSnapshot, id: UUID) {
        guard id == diagnosticsID else { return }
        activeCodec = native?.codec
        receivedBitsPerSecond = native?.reception?.bitrate
        roundTripMilliseconds = native?.roundTripMilliseconds
        decodedAudioRate = native?.decodedAudioRate
        if stats == .standard {
            native?.logAudioDiagnostics()
            native?.logVideoDiagnostics(displayedFPS: presentedFPS, format: decodedFormat)
        }
        guard sample.avMetricSamples > lastMetricsSample else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = lastMetricsTime, now > last, sample.avMetricSamples == lastMetricsSample + 1 {
            presentedFPS = Int((Double(max(0, sample.avTotalFrames - sample.avDroppedFrames)) / (now - last)).rounded())
        }
        lastMetricsTime = now
        lastMetricsSample = sample.avMetricSamples
    }

    func applyQuality(_ limit: BoosteroidBitrate, size: BoosteroidMode) -> Bool {
        guard stage == .playing, let native, native.requestQuality(limit, size: requestedSize == size ? nil : size) else { return false }
        if bitrate != limit {
            bitrate = limit
            qualityDefaults.set(limit.mbps, forKey: BoosteroidBitrate.preferenceKey)
        }
        requestedSize = size
        return true
    }

    func setPresence(visible: Bool, focused: Bool) {
        native?.setPresence(visible: visible, focused: focused)
    }

    var canRejoin: Bool {
        guard stage == .cleanupRequired, !ending else { return false }
        switch ownership {
        case .allocated, .starting: return true
        default: return false
        }
    }

    var canCancelAccountQueue: Bool {
        if case .restoredQueue = ownership {
            return stage == .cleanupRequired && !ending
        }
        return false
    }

    func endAccountQueue() async {
        guard canCancelAccountQueue else { return }
        await requestEnd(.cancelAccountQueue)
    }

    func cancelRecoveryTarget() {
        recoveryTarget = nil
    }

    func confirmRecoveryTarget(_ target: RecoveryTarget) async {
        guard stage == .cleanupRequired, !ending, recoveryTarget == target else { return }
        recoveryTarget = nil
        switch target.action {
        case .rejoin: rejoin(expectedSessionID: target.sessionID)
        case .end:
            await requestEnd(.endTarget(target.sessionID))
        }
    }

    var awaitingFirstFrame: Bool {
        stage == .connecting || stage == .rejoining
    }

    func cancelRejoin() {
        guard stage == .rejoining, !ending else { return }
        rejoinID = nil
        setup?.cancel()
        setup = nil
        releaseMedia()
        stage = .cleanupRequired
    }

    func releaseIdleRecovery() {
        guard stage == .cleanupRequired || stage == .ending, let lease, lease.id == coordinator.serverSession?.id else { return }
        // Join only an existing End. Leaving sign-in must never initiate a provider mutation.
        if coordinator.isEndingServerSession, let pending = coordinator.endServerSessionInBackground(lease) {
            Task {
                guard await !pending.value else { return }
                try? await setup?.wait()
                releaseLocalRecoveryLease()
            }
        } else if ending, let setup {
            Task {
                try? await setup.wait()
                releaseLocalRecoveryLease()
            }
        } else {
            releaseLocalRecoveryLease()
        }
    }

    private func releaseLocalRecoveryLease() {
        guard stage == .cleanupRequired, !ending, setup == nil, peer == nil,
              !coordinator.isEndingServerSession, let lease, lease.id == coordinator.serverSession?.id else { return }
        coordinator.endServerSession(lease)
        self.lease = nil
        stage = .ended
    }

    func rejoin() {
        rejoin(expectedSessionID: nil)
    }

    private func rejoin(expectedSessionID: String?, automatic: Bool = false) {
        guard canRejoin, let surface, let lease, !ending else { return }
        let sink = surface.nativeFrameSink()
        if !automatic {
            retriedLostConnection = false
        }
        let attempt = UUID()
        rejoinID = attempt
        stage = .rejoining
        launchDiagnostic = nil
        endDiagnostic = nil
        setup = BoosteroidPendingWork { [self] in
            defer {
                if rejoinID == attempt {
                    setup = nil
                    rejoinID = nil
                    if stage == .cleanupRequired {
                        ending = false
                    }
                }
            }
            do {
                try Task.checkCancellation()
                if let mediaDrain {
                    operation = "native/close"
                    try await withBoosteroidTimeout(cleanupTimeout) { try await mediaDrain.wait() }
                    try Task.checkCancellation()
                    self.mediaDrain = nil
                }
                if automatic {
                    try await Task.sleep(for: .seconds(1))
                }
                operation = "rejoin/last-session"
                let last = try await read { try await $0.lastSession() }
                guard !ending, rejoinID == attempt else { return }
                let start: BoosteroidAllocation.Start
                switch ownership {
                case let .allocated(owned):
                    if automatic, last == nil {
                        throw BoosteroidError.invalidResponse
                    }
                    if let last, !(last.sessionId == owned.sessionId && last.appId == allocation.gameID && last.live) {
                        throw BoosteroidError.invalidResponse
                    }
                    start = owned
                case .starting:
                    guard let last, last.live, last.appId == allocation.gameID,
                          let id = last.sessionId, BoosteroidAllocation.usableIdentifier(id) else { throw BoosteroidError.invalidResponse }
                    if let expectedSessionID {
                        guard expectedSessionID == id else { throw BoosteroidError.invalidResponse }
                    } else {
                        recoveryTarget = RecoveryTarget(sessionID: id, action: .rejoin)
                        stage = .cleanupRequired
                        return
                    }
                    start = .init(sessionId: id, gateways: nil)
                    ownership = .allocated(start)
                    await persistence.saveBoosteroidSession(.init(appID: allocation.gameID, sessionID: id, startSubmittedAt: startSubmittedAt), accountID: allocation.accountID)
                default: return
                }
                guard !ending, rejoinID == attempt else { return }
                if lease.serverSessionID != start.sessionId {
                    self.lease = try coordinator.bindServerSession(lease, to: start.sessionId)
                }
                try await connect(start: start, sink: sink)
            } catch {
                guard !ending, rejoinID == attempt else { return }
                launchDiagnostic = BoosteroidError.diagnostic(operation, error)
                stage = .cleanupRequired
            }
        }
    }

    func endFromRecovery() async {
        guard stage == .cleanupRequired else { return }
        await requestEnd(.discover)
    }

    private func requestEnd(_ intent: EndIntent) async {
        let id = UUID()
        nextEndIntent = (id, intent)
        await end()
        if nextEndIntent?.id == id {
            nextEndIntent = nil
        }
    }

    var isRestoringRecovery: Bool {
        recoveryOnly && stage == .allocating
    }

    func didEnterBackground() async {
        if stage == .rejoining {
            cancelRejoin(); return
        }
        if recoveryOnly, peer == nil {
            return
        }
        switch stage {
        case .cleanupRequired, .ended, .failed, .ending: return
        default: await end()
        }
    }

    func end() async {
        guard let lease else { stage = .ended; return }
        if await coordinator.endServerSessionUsingProvider(lease) {
            self.lease = nil
            stage = .ended
        }
    }

    private func reconcile(forProviderSwitch: Bool = false) async -> Bool {
        ending = true
        cancelGatewaySelection()
        if operation == "details/gateway", case .allocated = ownership {
            setup?.cancel()
        }
        if let activityPrompt {
            dismissActivity(activityPrompt)
        }
        native?.setOverlay(true)
        let intent = forProviderSwitch ? .endAndSwitch : (nextEndIntent?.intent ?? .check)
        stage = .ending
        nextEndIntent = nil
        recoveryTarget = nil
        endDiagnostic = nil
        cleanupOperation = operation
        queue?.close()
        var confirmed = false
        do {
            confirmed = try await withBoosteroidTimeout(cleanupTimeout) { [self] in
                try await finishCleanup(intent)
            }
        } catch {
            setup?.cancel()
            // The original socket is closed. A late enqueue cannot prove who owns the current queue.
            if case .queue = ownership {
                ownership = .restoredQueue
            }
            let step = cleanupOperation ?? "cleanup"
            if (error as? URLError)?.code == .timedOut {
                endDiagnostic = step + " · " + L10n.text("provider_sync_timed_out")
            } else {
                endDiagnostic = BoosteroidError.diagnostic(step, error)
            }
            releaseMedia()
        }
        if confirmed, wroteJournal {
            await persistence.saveBoosteroidSession(nil, accountID: allocation.accountID)
        }
        stage = confirmed ? .ended : .cleanupRequired
        cleanupOperation = nil
        // A late start response still owns its journal write. Keep it from proceeding to playback.
        ending = setup != nil
        return confirmed
    }

    private func finishCleanup(_ intent: EndIntent) async throws -> Bool {
        try await setup?.wait()
        let confirmed = try await reconcileOwnership(intent)
        if confirmed {
            // If local shutdown takes longer than the deadline, a retry only waits for that shutdown.
            ownership = .local
        } else if endDiagnostic == nil {
            endDiagnostic = (cleanupOperation ?? "cleanup") + " · pending"
        }
        cleanupOperation = "native/close"
        releaseMedia()
        try await mediaDrain?.wait()
        mediaDrain = nil
        return confirmed
    }

    private func reconcileOwnership(_ intent: EndIntent) async throws -> Bool {
        try Task.checkCancellation()
        cleanupOperation = "last-session"
        var confirmed = false
        switch ownership {
        case .local: confirmed = true
        case .queue:
            cleanupOperation = "dequeue"
            do { try await withdrawQueue() } catch {
                ownership = .restoredQueue
                throw error
            }
            confirmed = true
        case .restoredQueue:
            // The account queue may have changed while the app was closed.
            cleanupOperation = "queue/recovery"
            if case .cancelAccountQueue = intent {
                cleanupOperation = "dequeue"
                try await withdrawQueue()
                confirmed = true
            } else {
                confirmed = try await reconcileRestoredQueue()
            }
        case .starting:
            let last = try await read { try await $0.lastSession() }
            if case let .endTarget(expected) = intent {
                guard let last, last.live, last.appId == allocation.gameID, last.sessionId == expected else {
                    throw BoosteroidError.invalidResponse
                }
                let start = BoosteroidAllocation.Start(sessionId: expected, gateways: nil)
                // The coordinator freezes its lease during End. The journal retains this exact VM if End needs a retry.
                ownership = .allocated(start)
                await persistence.saveBoosteroidSession(.init(appID: allocation.gameID, sessionID: expected, startSubmittedAt: startSubmittedAt), accountID: allocation.accountID)
                confirmed = try await endConfirmedSession(start)
            } else if let last, last.appId == allocation.gameID, let id = last.sessionId, BoosteroidAllocation.usableIdentifier(id),
                      last.live, case .discover = intent
            {
                recoveryTarget = RecoveryTarget(sessionID: id, action: .end)
            } else if observedStartBaseline, let last, last.appId == allocation.gameID, let id = last.sessionId,
                      BoosteroidAllocation.usableIdentifier(id), id != previousSessionID, last.ended
            {
                confirmed = try await read { try await $0.activeCount() } == 0
            } else if let startSubmittedAt, last == nil || last?.ended == true {
                let remaining = startSubmittedAt.addingTimeInterval(60).timeIntervalSinceNow
                if remaining > 0 {
                    endDiagnostic = L10n.text("try_again") + " · " + Duration.seconds(remaining.rounded(.up)).formatted(.units(allowed: [.seconds]))
                    return false
                }
                // Allow time for a submitted start to appear before checking for an absent VM.
                cleanupOperation = "last-session/live"
                if try await read({ try await $0.hasNoLiveSession() }) {
                    try await Task.sleep(for: .seconds(1))
                    confirmed = try await read { try await $0.hasNoLiveSession() }
                }
            }
        case let .allocated(start):
            switch intent {
            case .discover, .endAndSwitch: confirmed = try await endConfirmedSession(start)
            default: confirmed = try await endAllocatedSession(start)
            }
        }
        return confirmed
    }

    private func endConfirmedSession(_ start: BoosteroidAllocation.Start) async throws -> Bool {
        if control == nil, try await finishDetachedSession(start) {
            return try await observeEnd(start)
        }
        return try await endAllocatedSession(start)
    }

    /// Explicit recovery after losing the native socket. Finish targets the VM recorded for this account.
    private func finishDetachedSession(_ start: BoosteroidAllocation.Start) async throws -> Bool {
        cleanupOperation = "last-session"
        guard let last = try await read({ try await $0.lastSession() }), last.live else { return false }
        guard last.appId == allocation.gameID, last.sessionId == start.sessionId else {
            throw BoosteroidError.invalidResponse
        }
        cleanupOperation = "session/finish"
        try Task.checkCancellation()
        do {
            try await allocation.finish(sessionID: start.sessionId)
        } catch let BoosteroidError.status(status, _) where [404, 405, 501].contains(status) {
            return false
        } catch {
            try Task.checkCancellation()
            endDiagnostic = BoosteroidError.diagnostic("session/finish", error)
        }
        return true
    }

    private func endAllocatedSession(_ start: BoosteroidAllocation.Start) async throws -> Bool {
        try Task.checkCancellation()
        let terminate = #"{"type":"settings","action":"terminating"}"#
        do {
            let socket: any BoosteroidControlSocket
            let needsOpen = control == nil
            if let control {
                socket = control
            } else {
                cleanupOperation = "last-session"
                if await (try? read { try await $0.confirmedEnd(sessionID: start.sessionId) }) == true {
                    return true
                }
                try Task.checkCancellation()
                cleanupOperation = "details/gateway"
                let url = try await read { try await $0.controlURL(for: start, width: mode.width, height: mode.height) }
                socket = makeSocket(url)
            }
            defer {
                if needsOpen {
                    socket.close()
                }
            }
            cleanupOperation = "terminate"
            try await withBoosteroidTimeout(.seconds(5)) {
                try await withTaskCancellationHandler {
                    try Task.checkCancellation()
                    if needsOpen {
                        try await socket.open()
                    }
                    try Task.checkCancellation()
                    try await socket.send(terminate)
                } onCancel: { socket.close() }
            }
        } catch {
            try Task.checkCancellation()
            // A send error can race the server closing the socket after processing End.
            endDiagnostic = BoosteroidError.diagnostic(cleanupOperation ?? "terminate", error)
            // A VM that failed provisioning can disappear without ever producing a terminal history row.
            if case let BoosteroidError.status(status, _) = error, [404, 410].contains(status),
               let startSubmittedAt, Date().timeIntervalSince(startSubmittedAt) >= 60,
               try await read({ try await $0.detailsAreGone(sessionID: start.sessionId) })
            {
                let last = try await read { try await $0.lastSession() }
                if last == nil || last?.ended == true, try await read({ try await $0.hasNoLiveSession() }) {
                    try await Task.sleep(for: .seconds(1))
                    if try await read({ try await $0.hasNoLiveSession() }) {
                        return true
                    }
                }
            }
        }
        releaseMedia()
        return try await observeEnd(start)
    }

    private func observeEnd(_ start: BoosteroidAllocation.Start) async throws -> Bool {
        cleanupOperation = "last-session"
        for attempt in 0 ..< 6 {
            try Task.checkCancellation()
            do {
                if try await read({ try await $0.confirmedEnd(sessionID: start.sessionId) }) {
                    endDiagnostic = nil
                    return true
                }
            } catch let BoosteroidError.status(status, _) where status == 404 || status == 409 || (500 ..< 600).contains(status) {
                endDiagnostic = "last-session · HTTP \(status)"
            } catch let error as URLError where error.code != .cancelled {
                endDiagnostic = BoosteroidError.diagnostic("last-session", error)
            }
            if attempt < 5 {
                try await Task.sleep(for: .seconds(1))
            }
        }
        return false
    }

    private func withdrawQueue() async throws {
        do { try await allocation.dequeue() } catch let BoosteroidError.status(401, code) {
            if let renewTokens {
                allocation.tokens = try await renewTokens(allocation.tokens)
            }
            // Dequeue is account-wide. Leave the next write to an explicit End/reconciliation.
            throw BoosteroidError.status(401, code: code)
        }
    }

    private func reconcileRestoredQueue() async throws -> Bool {
        let socket = makeSocket(allocation.queueURL)
        let timeout = Task {
            try await Task.sleep(for: .seconds(5))
            socket.close()
        }
        defer { timeout.cancel(); socket.close() }
        try await socket.open()
        while true {
            let data = try await socket.receive()
            switch try BoosteroidQueueEvent(data: data, gameID: allocation.gameID) {
            case .waiting, .admitted:
                // This event identifies a game, not which device submitted the account queue entry.
                return false
            case .removed: return true
            case .unrelated: continue
            }
        }
    }

    private func releaseMedia(keepingRoutes: Bool = false) {
        if !keepingRoutes {
            cancelGatewaySelection()
        }
        connectionID = UUID()
        if let activityPrompt {
            dismissActivity(activityPrompt)
        }
        stats = .off
        startupProgress = nil
        watchdog?.cancel()
        watchdog = nil
        if let native {
            let stopped = native.stop()
            let receiver = reader
            mediaDrain = BoosteroidPendingWork {
                await stopped.value
                receiver?.cancel()
            }
        } else {
            control?.close()
            reader?.cancel()
        }
        native = nil
        desktopControls = false
        keyboardButtonSymbol = nil
        enteringText = false
        overlay = false
        control = nil
        reader = nil
        if let peer {
            coordinator.releaseLocalPeer(peer)
        }
        peer = nil
    }
}

/// A caller can stop waiting without abandoning the underlying start or native shutdown.
@MainActor
private final class BoosteroidPendingWork {
    private var task: Task<Void, Never>?
    private var waiters: [UUID: AsyncStream<Void>.Continuation] = [:]

    init(_ operation: @escaping @MainActor () async -> Void) {
        task = Task { [self] in
            await operation()
            task = nil
            for waiter in waiters.values {
                waiter.finish()
            }
            waiters.removeAll()
        }
    }

    func wait() async throws {
        try Task.checkCancellation()
        guard task != nil else { return }
        let id = UUID()
        let (events, completion) = AsyncStream<Void>.makeStream()
        waiters[id] = completion
        defer { waiters.removeValue(forKey: id) }
        for await _ in events {}
        try Task.checkCancellation()
    }

    func cancel() {
        task?.cancel()
    }
}

nonisolated struct BoosteroidSessionRecord: Codable, Equatable, Sendable {
    let appID: Int
    let sessionID: String?
    var awaitingStart = false
    var previousSessionID: String?
    var observedStartBaseline: Bool?
    var startSubmittedAt: Date?
}
