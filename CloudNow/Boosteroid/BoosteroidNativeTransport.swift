import Foundation
import GameController
import Network
import os
import Synchronization
import UIKit
import VideoToolbox

nonisolated enum BoosteroidMode: String, CaseIterable, Identifiable {
    case fullHD = "1080p AVC"
    case quadHD = "1440p60 SDR · HEVC"
    case ultraHD = "2160p60 SDR · HEVC"

    static let preferenceKey = "boosteroid.stream.resolution"

    func available(in modes: [Self]) -> Self {
        modes.contains(self) ? self : .fullHD
    }

    var id: Self {
        self
    }

    var width: Int {
        switch self {
        case .fullHD: 1920
        case .quadHD: 2560
        case .ultraHD: 3840
        }
    }

    var height: Int {
        switch self {
        case .fullHD: 1080
        case .quadHD: 1440
        case .ultraHD: 2160
        }
    }

    var label: String {
        "\(height)p60 · SDR"
    }

    var codec: BoosteroidVideoCodec {
        self == .fullHD ? .avc : .hevc
    }

    static func supported(width: Int, height: Int, refreshRate: Int, hardwareHEVC: Bool) -> [Self] {
        allCases.filter { $0 == .fullHD || (hardwareHEVC && refreshRate >= 60 && width >= $0.width && height >= $0.height) }
    }

    @MainActor static var deviceModes: [Self] {
        guard let screen = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first?.screen else { return [.fullHD] }
        let size = screen.currentMode?.size ?? screen.nativeBounds.size
        return supported(width: Int(size.width), height: Int(size.height), refreshRate: screen.maximumFramesPerSecond,
                         hardwareHEVC: VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC))
    }
}

nonisolated protocol BoosteroidMediaFlow: Sendable {
    func run(socket: any BoosteroidControlSocket, receive: @escaping @Sendable (Data) async throws -> Void) async throws
}

extension BoosteroidMediaFlow {
    /// Keep a receive posted while VideoToolbox submits a picture. Preserve the
    /// arrival clock, skip stale backlog and cancel the producer with the consumer.
    nonisolated func runVideo(socket: any BoosteroidControlSocket, buffered: Bool, stats: BoosteroidDatagramStats = .init(),
                              receive: @escaping @Sendable (Data, ContinuousClock.Instant) async throws -> Void) async throws
    {
        guard buffered else {
            try await run(socket: socket) { data in
                guard stats.accepts(data) else { return }
                try await receive(data, .now)
            }
            return
        }
        let (packets, source) = AsyncThrowingStream<(Data, ContinuousClock.Instant), Error>.makeStream(bufferingPolicy: .bufferingNewest(360))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    try await self.run(socket: socket) { data in
                        guard stats.accepts(data) else { return }
                        source.yield((data, .now))
                    }
                    source.finish()
                } catch {
                    source.finish(throwing: error)
                }
            }
            defer { group.cancelAll() }
            for try await (data, arrival) in packets {
                try Task.checkCancellation()
                if ContinuousClock.now - arrival < BoosteroidVideoPackets.lifetime {
                    try await receive(data, arrival)
                }
            }
        }
    }
}

nonisolated protocol BoosteroidPointerChannel: Sendable {
    func sendPointer(_ packet: Data)
}

final nonisolated class BoosteroidDatagramFlow: BoosteroidMediaFlow, BoosteroidPointerChannel {
    private let associated = Mutex(false)

    func sendPointer(_ packet: Data) {
        guard associated.withLock({ $0 }) else { return }
        connection.send(content: packet, completion: .idempotent)
    }

    private let connection: NWConnection
    private let sleep: @Sendable (Duration) async throws -> Void

    init(host: String, port: UInt16, sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) throws {
        self.sleep = sleep
        guard let port = NWEndpoint.Port(rawValue: port), port.rawValue != 0 else { throw BoosteroidError.invalidResponse }
        connection = NWConnection(host: NWEndpoint.Host(host), port: port, using: .udp)
    }

    func run(socket: any BoosteroidControlSocket, receive: @escaping @Sendable (Data) async throws -> Void) async throws {
        connection.start(queue: DispatchQueue(label: "CloudNow.Boosteroid.UDP", qos: .userInteractive))
        let keepalive = Task {
            for index in 0 ..< Int.max {
                try Task.checkCancellation()
                let payload = index < 10 ? "ping" : #"{"type":"keepalive"}"#
                connection.send(content: Data(payload.utf8), completion: .idempotent)
                try await sleep(index < 9 ? .milliseconds(100) : .seconds(10))
            }
        }
        defer { self.associated.withLock { $0 = false }; keepalive.cancel(); connection.cancel() }
        var associated = false
        try await withTaskCancellationHandler {
            while !Task.isCancelled {
                let data = try await Self.receiveDatagram { reply in
                    connection.receiveMessage { data, _, _, error in reply(data, error) }
                }
                try Task.checkCancellation()
                if associated {
                    try await receive(data)
                } else if data.count <= 4096, let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                          object["type"] as? String == "settings", let action = object["action"] as? String,
                          action != "terminating", let text = String(data: data, encoding: .utf8)
                {
                    try await socket.send(text)
                    self.associated.withLock { $0 = true }
                    associated = true
                }
            }
        } onCancel: { self.connection.cancel() }
    }

    static func receiveDatagram(_ receive: (@escaping @Sendable (Data?, NWError?) -> Void) -> Void) async throws -> Data {
        let outstanding = Mutex<CheckedContinuation<Data, Error>?>(nil)
        @Sendable func takeReply() -> CheckedContinuation<Data, Error>? {
            outstanding.withLock { stored in
                let reply = stored
                stored = nil
                return reply
            }
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let installed = outstanding.withLock { stored in
                    guard !Task.isCancelled else { return false }
                    stored = continuation
                    return true
                }
                guard installed else { continuation.resume(throwing: CancellationError()); return }
                receive { data, error in
                    guard let reply = takeReply() else { return }
                    if let error {
                        reply.resume(throwing: error)
                    } else if let data {
                        reply.resume(returning: data)
                    } else {
                        reply.resume(throwing: BoosteroidError.invalidResponse)
                    }
                }
            }
        } onCancel: {
            takeReply()?.resume(throwing: CancellationError())
        }
    }
}

@MainActor
final class BoosteroidNativeTransport {
    private struct Endpoint: Equatable {
        let ip: String
        let video: UInt16
        let audio: UInt16
    }

    private let socket: any BoosteroidControlSocket
    private let makeFlow: @Sendable (String, UInt16) throws -> any BoosteroidMediaFlow
    var lastPresentedFrame: ContinuousClock.Instant? {
        presentationEpoch.lastFrame
    }

    private var stopped: Task<Void, Never>?
    private var presentationEpoch = BoosteroidPresentationEpoch()
    private let mode: BoosteroidMode
    private let present: @Sendable (CVPixelBuffer) -> Void
    private let failure: (Error) -> Void
    private let menu: () -> Void
    private let ready: () -> Void
    private var key: BoosteroidMediaKey?
    private var endpoint: Endpoint?
    private(set) var quality: BoosteroidSessionQuality
    private(set) var decision: BoosteroidSessionDecision?
    private var datagrams = BoosteroidDatagramStats()
    private var serverSize: (width: Int, height: Int)?
    private let started = ContinuousClock.now
    private var page: (visible: Bool, focused: Bool)?
    var codec: BoosteroidVideoCodec? {
        decision?.codec
    }

    var roundTripMilliseconds: Int? {
        guard let duration = rtt.estimate(at: .now) else { return nil }
        return Int(duration / .milliseconds(1))
    }

    private func trace(_ event: String) {
        let elapsed = Int((ContinuousClock.now - started) / .milliseconds(1))
        log.debug("Session +\(elapsed, privacy: .public)ms \(event, privacy: .public)")
    }

    var decodedAudioRate: Double? {
        audio?.decodedAudioRate
    }

    func logAudioDiagnostics() {
        audio?.logDiagnostics()
    }

    private var tasks: [Task<Void, Never>] = []
    private var draining: Task<Void, Never>?
    private var audio: BoosteroidAudioPlayer?
    private var controls: BoosteroidControlQueue?
    private var pointerChannel: (any BoosteroidPointerChannel)?
    private var decoder: BoosteroidVideoDecoder?
    private var rtt = BoosteroidStreamRTT()
    private let log = Logger(subsystem: "com.owenselles.CloudNow2", category: "BoosteroidVideo")
    private(set) var reception: BoosteroidReception.Report?
    private var queueAge = Duration.zero
    private var noPictureSince: ContinuousClock.Instant?
    private let duplicatePointer: Bool
    private let reportsEnabled: Bool
    // Reserve room for every pad's releases and disconnect, even when controls is full.
    private var shutdownMessages: [String] = []
    private var overflowed = false
    private var textCompletion: (@MainActor @Sendable (ControllerTextEntrySubmissionResult) -> Void)?
    var isSendingText: Bool {
        textCompletion != nil
    }

    private var keyboardConnected = false
    private var cursorVisible = false
    private let activityRequested: (Int) -> Void
    private let startupProgress: (Int) -> Void
    private let keyboard: () -> Void
    private let keyboardSymbolChanged: (String?) -> Void
    private var writer: Task<Void, Never>?
    private let controllers: () -> [GCController]
    private let makeRumble: (GCController) -> BoosteroidRumble?
    private var gamepad: BoosteroidGamepad?
    private var generation = UUID()
    private var lastRecovery = ContinuousClock.now - .seconds(1)
    private var receivedFrame = false
    private var closed = false
    private var overlayVisible = false

    init(socket: any BoosteroidControlSocket, mode: BoosteroidMode, present: @escaping @Sendable (CVPixelBuffer) -> Void,
         menu: @escaping () -> Void, ready: @escaping () -> Void, failure: @escaping (Error) -> Void,
         keyboard: @escaping () -> Void = {}, keyboardSymbolChanged: @escaping (String?) -> Void = { _ in },
         startupProgress: @escaping (Int) -> Void = { _ in }, activityRequested: @escaping (Int) -> Void = { _ in }, controllers: @escaping () -> [GCController] = GCController.controllers,
         makeRumble: @escaping (GCController) -> BoosteroidRumble? = { BoosteroidRumble.forController($0) },
         duplicatePointer: Bool = UserDefaults.standard.bool(forKey: "boosteroid.experimental.udpPointer"),
         reportsEnabled: Bool = !UserDefaults.standard.bool(forKey: "boosteroid.disableReceptionReports"),
         quality: BoosteroidSessionQuality? = nil,
         makeFlow: @escaping @Sendable (String, UInt16) throws -> any BoosteroidMediaFlow = { try BoosteroidDatagramFlow(host: $0, port: $1) })
    {
        self.activityRequested = activityRequested
        self.startupProgress = startupProgress
        self.keyboard = keyboard
        self.keyboardSymbolChanged = keyboardSymbolChanged
        self.controllers = controllers
        self.makeRumble = makeRumble
        self.duplicatePointer = duplicatePointer
        self.reportsEnabled = reportsEnabled
        self.makeFlow = makeFlow
        self.socket = socket
        self.mode = mode
        self.quality = quality ?? BoosteroidSessionQuality(mode: mode)
        self.present = present
        self.menu = menu
        self.ready = ready
        self.failure = failure
    }

    func run() async throws {
        try await socket.open()
        guard !closed else { throw CancellationError() }
        let outbox = BoosteroidControlQueue()
        controls = outbox
        writer = Task {
            do {
                for await _ in outbox.events {
                    while let batch = outbox.next() {
                        if let timestamp = batch.timestamp {
                            rtt.sent(timestamp, at: .now)
                        }
                        if let pointerChannel, let copy = batch.pointerCopy {
                            pointerChannel.sendPointer(copy)
                        }
                        for message in batch.messages {
                            try Task.checkCancellation()
                            try await socket.send(message)
                        }
                        if batch.confirmsText {
                            finishText(.accepted)
                        }
                    }
                }
                for message in shutdownMessages {
                    try Task.checkCancellation()
                    try await socket.send(message)
                }
            } catch {
                controls?.finish()
                controls = nil
                finishText(.sendFailed)
                if !closed {
                    failure(error)
                }
            }
        }
        setPresence(visible: true, focused: true)
        while !closed {
            let data = try await socket.receive()
            guard !closed else { return }
            try handle(data)
        }
    }

    private func queue(_ message: [String: Any]) {
        guard let controls else { return }
        if closed {
            if let text = BoosteroidControlQueue.encode(message) {
                shutdownMessages.append(text)
            }
        } else if overflowed || !controls.enqueue(message) {
            // Pad state already reflects the entire sample. Preserve rejected releases
            // before stop() generates the remaining releases and disconnects.
            if BoosteroidControlQueue.isRelease(message), let text = BoosteroidControlQueue.encode(message) {
                shutdownMessages.append(text)
            }
            guard !overflowed else { return }
            overflowed = true
            // Let the rest of this synchronous sample reach the shutdown buffer.
            Task {
                if !closed {
                    failure(BoosteroidError.invalidResponse)
                }
            }
        }
    }

    func setDesktop(_ enabled: Bool) {
        gamepad?.setDesktop(enabled)
    }

    func sendText(_ text: String, completion: @escaping @MainActor @Sendable (ControllerTextEntrySubmissionResult) -> Void) {
        let events: [KeyboardReplayEvent]
        switch KeyboardReplayPlanner.plan(for: text, keyboardLayout: KeyboardReplayLayout.englishUS.rawValue, appendEnter: false) {
        case let .supported(plan): events = plan.events
        case .unsupportedCharacters: completion(.unsupportedCharacters); return
        case .unsupportedLayout: completion(.unsupportedKeyboardLayout); return
        case .tooLong: completion(.tooLong); return
        }
        sendKeys(events.map { (Int($0.virtualKey), $0.down) }, completion: completion)
    }

    func sendEditingKey(_ key: ControllerTextEditingKey, completion: @escaping @MainActor @Sendable (ControllerTextEntrySubmissionResult) -> Void) {
        sendKeys([(key.rawValue, true), (key.rawValue, false)], completion: completion)
    }

    private func sendKeys(_ keys: [(code: Int, down: Bool)], completion: @escaping @MainActor @Sendable (ControllerTextEntrySubmissionResult) -> Void) {
        guard let controls, let desktop = gamepad?.desktop, !closed, textCompletion == nil else {
            completion(.sendFailed)
            return
        }
        var frames: [[String: Any]] = []
        if !keyboardConnected {
            frames.append(["type": "keyboard", "action": "connected", "CapslockState": false, "NumlockState": false,
                           "LShiftBtnState": false, "RShiftBtnState": false, "LCtrlBtnState": false, "RCtrlBtnState": false,
                           "LAltBtnState": false, "RAltBtnState": false])
        }
        for key in keys {
            frames.append(["type": "keyboard", "action": "button", "code": key.code, "isPressed": key.down,
                           "id_cmd": desktop.nextCommandID(), "from_udp": false])
        }
        do {
            let messages = try frames.map { frame in
                let data = try JSONSerialization.data(withJSONObject: frame)
                guard let message = String(data: data, encoding: .utf8) else { throw BoosteroidError.invalidResponse }
                return message
            }
            textCompletion = completion
            if controls.enqueue(.init(messages: messages, confirmsText: true)) {
                keyboardConnected = true
            } else {
                finishText(.sendFailed)
            }
        } catch {
            completion(.sendFailed)
        }
    }

    private func finishText(_ result: ControllerTextEntrySubmissionResult) {
        let completion = textCompletion
        textCompletion = nil
        completion?(result)
    }

    func setOverlay(_ visible: Bool) {
        overlayVisible = visible
        gamepad?.setOverlay(visible)
    }

    func confirmActivity() {
        queue(["type": "settings", "action": "activity", "value": "I am here"])
    }

    func setPresence(visible: Bool, focused: Bool) {
        guard !closed, controls != nil, page?.visible != visible || page?.focused != focused else { return }
        page = (visible, focused)
        queue(["type": "stream", "action": "page", "is_visible": visible, "is_focus": focused])
    }

    /// Queue a confirmed edit as one ordered batch so a full writer cannot
    /// apply just one half of a size and bitrate change.
    func requestQuality(_ bitrate: BoosteroidBitrate, size: BoosteroidMode? = nil) -> Bool {
        guard !closed, let controls else { return false }
        var messages: [String] = []
        if quality.bitrate != bitrate {
            guard let limit = BoosteroidControlQueue.encode(["type": "stream", "action": "bitrate_max", "value": bitrate.bitsPerSecond]) else { return false }
            messages.append(limit)
        }
        if let size {
            guard size.width <= mode.width, let resize = BoosteroidControlQueue.encode(sizeMessage(size)) else { return false }
            messages.append(resize)
        }
        guard !messages.isEmpty else { return true }
        guard controls.enqueue(.init(messages: messages)) else { return false }
        quality.bitrate = bitrate
        trace("bitrate_max=\(bitrate.bitsPerSecond) requestedHeight=\(size?.height ?? 0)")
        return true
    }

    private func sizeMessage(_ size: BoosteroidMode) -> [String: Any] {
        ["type": "stream", "action": "screenSize", "value": ["width": size.width, "height": size.height]]
    }

    func requestSize(_ size: BoosteroidMode) {
        guard !closed, size.width <= mode.width else { return }
        queue(sizeMessage(size))
    }

    private func handle(_ data: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        switch (object["type"] as? String, object["action"] as? String) {
        case ("stream", "getstatus"):
            trace("status codec=\(quality.codec.rawValue) fps=60 limit=\(quality.bitrate.bitsPerSecond) size=\(mode.width)x\(mode.height)")
            queue(quality.status)
        case ("settings", "streamIds"):
            let fields = object["value"] as? [String: Any] ?? object
            if let width = fields["width"] as? Int, let height = fields["height"] as? Int, width > 0, height > 0 {
                serverSize = (width, height)
            }
        case ("stream", "setstatus"):
            let next = try BoosteroidSessionDecision(value: object["value"], offered: quality.codec)
            trace("setstatus codec=\(next.codec.rawValue) proto=\(next.version) fps=\(next.frameRate ?? 0) svc=\(next.svc ?? -1) mtu=\(next.mtu ?? 0)")
            controls?.pointerInterval = next.mouseDriver ? .milliseconds(5) : .milliseconds(1)
            let previous = decision
            decision = next
            guard next.codec != previous?.codec || next.version != previous?.version else { return }
            if gamepad == nil {
                let gamepad = BoosteroidGamepad(controllers: controllers, send: { [weak self] in self?.queue($0) }, menu: menu, keyboard: keyboard, keyboardSymbolChanged: keyboardSymbolChanged, makeRumble: makeRumble)
                self.gamepad = gamepad
                gamepad.desktop.setCursorVisible(cursorVisible)
                gamepad.setOverlay(overlayVisible)
                gamepad.start()
            }
            try configureMedia()
        case ("stream", "bitrate"):
            if let timestamp = object["time"] as? Int64, let decoder {
                rtt.echoed(timestamp, at: .now)
                Task { [rtt] in await decoder.updateRTT(rtt) }
            }
        case ("stream", "key"):
            guard let hex = object["value"] as? String else { throw BoosteroidError.invalidResponse }
            let next = try BoosteroidMediaKey(hex: hex)
            queue(["type": "stream", "action": "key", "value": "ok"])
            guard next != key else { return }
            trace("key installed")
            key = next
            try configureMedia()
        case ("settings", "udpforward"):
            guard let ip = object["ip"] as? String, IPv4Address(ip) != nil || IPv6Address(ip) != nil,
                  let v = object["videoport"] as? Int, let a = object["audioport"] as? Int, v != a,
                  let video = UInt16(exactly: v), let audio = UInt16(exactly: a), video > 0, audio > 0 else { throw BoosteroidError.invalidResponse }
            let next = Endpoint(ip: ip, video: video, audio: audio)
            guard next != endpoint else { return }
            trace("UDP endpoint changed")
            endpoint = next
            try configureMedia()
        case ("controller", "connected"):
            if let name = object["name"] as? String, let number = object["id"] as? NSNumber,
               CFGetTypeID(number) != CFBooleanGetTypeID(), let id = number as? Int
            {
                gamepad?.acknowledge(name: name, id: id)
            }
        case ("controller", "rumble"):
            if let command = BoosteroidRumble.decode(object) {
                gamepad?.rumble(command)
            }
        case ("cursor", "state"):
            if let visible = object["isVisible"] as? Bool {
                cursorVisible = visible
                gamepad?.desktop.setCursorVisible(visible)
            }
        case ("message", "activity"):
            if let time = object["time"] as? NSNumber, CFGetTypeID(time) != CFBooleanGetTypeID(),
               let minutes = Int32(exactly: time.doubleValue), minutes > 0
            {
                activityRequested(Int(minutes))
            }
        case ("settings", "progress"):
            if let value = object["value"] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
               (0 ... 100).contains(value.doubleValue)
            {
                startupProgress(value.intValue)
            }
        case ("settings", "terminating"): throw BoosteroidError.expired
        default: break
        }
    }

    private func configureMedia() throws {
        stopMedia()
        guard let key, let endpoint, let decision else { return }
        let codec = decision.codec
        let stats = BoosteroidDatagramStats()
        datagrams = stats
        let epoch = generation
        let videoFlow = try makeFlow(endpoint.ip, endpoint.video)
        let audioFlow = try makeFlow(endpoint.ip, endpoint.audio)
        let audio = try BoosteroidAudioPlayer { [weak self] in
            guard let self, generation == epoch else { return }
            failure(BoosteroidError.invalidResponse)
        }
        self.audio = audio
        let fence = BoosteroidPresentationEpoch()
        presentationEpoch = fence
        let video = BoosteroidVideoDecoder(codec: codec, requireHardware: mode != .fullHD || codec == .hevc, present: { [weak self, present] buffer in
            guard fence.submit(buffer, to: present) else { return }
            Task { @MainActor in
                if let self, self.generation == epoch, !self.receivedFrame {
                    self.trace("first frame")
                    self.receivedFrame = true
                    self.ready()
                }
            }
        })
        decoder = video
        if duplicatePointer {
            pointerChannel = videoFlow as? any BoosteroidPointerChannel
        }
        tasks.append(Task.detached(priority: .userInitiated) { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
                if let feedback = await video.feedback() {
                    await self?.sendFeedback(feedback, epoch: epoch)
                }
            }
        })
        let version = decision.version
        let buffered = UserDefaults.standard.bool(forKey: "boosteroid.experimental.videoReadAhead")
        tasks.append(Task { [weak self, socket] in
            do {
                try await videoFlow.runVideo(socket: socket, buffered: buffered, stats: stats) { [weak self] data, arrival in
                    if await video.receive(data, key: key, arrival: arrival) {
                        await self?.requestKeyframe(epoch: epoch)
                    }
                }
            } catch {
                if !Task.isCancelled, self?.generation == epoch {
                    self?.failure(BoosteroidError.invalidResponse)
                }
            }
            await video.stop()
        })
        tasks.append(Task { [weak self, socket] in
            do {
                try await audioFlow.run(socket: socket) { [weak self] data in
                    let arrival = ContinuousClock.now
                    await self?.receiveAudio(data, epoch: epoch, version: version, key: key, arrival: arrival)
                }
            } catch {
                if !Task.isCancelled, self?.generation == epoch {
                    self?.failure(BoosteroidError.invalidResponse)
                }
            }
        })
    }

    private func sendFeedback(_ feedback: BoosteroidVideoDecoder.Feedback, epoch: UUID) {
        guard generation == epoch, !closed, let controls else { return }
        if feedback.needsKeyframe {
            requestKeyframe(epoch: epoch)
        }
        if let repair = feedback.repair {
            controls.feedback(["type": "stream", "action": "lostpackets", "value": repair.sequences], until: repair.deadline)
        }
        guard let report = feedback.report else { return }
        reception = report
        queueAge = controls.takePeakAge()
        if reportsEnabled {
            let time = Int64(Date().timeIntervalSince1970 * 1000)
            controls.feedback(report.message(time: time), until: .now + .milliseconds(250), timestamp: time)
        }
        guard receivedFrame, report.decoded == 0 else { noPictureSince = nil; return }
        requestKeyframe(epoch: epoch)
        if let noPictureSince {
            if ContinuousClock.now - noPictureSince >= .seconds(9) {
                failure(BoosteroidError.invalidResponse)
            }
        } else {
            noPictureSince = .now
        }
    }

    func logVideoDiagnostics(displayedFPS: Int?, format: DecodedVideoFormat?) {
        guard let report = reception else { return }
        let sizes = datagrams.snapshot
        let dimensions = "server=\(serverSize?.width ?? 0)x\(serverSize?.height ?? 0) coded=\(format?.width ?? 0)x\(format?.height ?? 0)"
        let packets = "probes=\(sizes.probes) largest=\(sizes.largestProbe) small=\(sizes.smaller) standard=\(sizes.expected) large=\(sizes.larger)"
        log.debug("\(dimensions, privacy: .public) \(packets, privacy: .public)")
        let timing = "gap=\(report.peakGap) blocked=\(report.peakBlocked) processing=\(report.peakProcessing) queue=\(queueAge) rtt=\(String(describing: rtt.estimate(at: .now)))"
        let samples = "bps=\(report.bitrate) packetLoss=\(report.packetLoss) frameLoss=\(report.frameLoss) received=\(report.received) decoded=\(report.decoded) repaired=\(report.repaired) displayedFPS=\(displayedFPS ?? 0) silence=\(report.silence)"
        log.debug("\(samples, privacy: .public) \(timing, privacy: .public)")
    }

    private func receiveAudio(_ data: Data, epoch: UUID, version: Int, key: BoosteroidMediaKey, arrival: ContinuousClock.Instant) {
        guard generation == epoch else { return }
        audio?.receive(data, version: version, key: key, arrival: arrival)
    }

    private func requestKeyframe(epoch: UUID) {
        guard generation == epoch, .now - lastRecovery >= .milliseconds(400) else { return }
        lastRecovery = .now
        controls?.feedback(["type": "stream", "action": "lostkeyframe"], until: lastRecovery + .milliseconds(400))
    }

    private func stopMedia() {
        presentationEpoch.invalidate()
        controls?.clearFeedback()
        decoder = nil
        pointerChannel = nil
        reception = nil
        noPictureSince = nil
        rtt = BoosteroidStreamRTT()
        lastRecovery = .now - .seconds(1)
        generation = UUID()
        if !tasks.isEmpty {
            let stopped = tasks, previous = draining
            stopped.forEach { $0.cancel() }
            tasks.removeAll()
            draining = Task {
                await previous?.value
                for task in stopped {
                    await task.value
                }
            }
        }
        audio?.stop()
        audio = nil
    }

    @discardableResult
    func stop() -> Task<Void, Never> {
        if let stopped {
            return stopped
        }
        closed = true
        finishText(.sendFailed)
        gamepad?.stop()
        gamepad = nil
        controls?.finish()
        controls = nil
        let sender = writer
        writer = nil
        stopMedia()
        let receivers = draining
        let stopped = Task { [socket] in
            let deadline = Task {
                try await Task.sleep(for: .milliseconds(500))
                sender?.cancel()
                socket.close()
            }
            await sender?.value
            deadline.cancel()
            socket.close()
            await receivers?.value
        }
        self.stopped = stopped
        return stopped
    }
}

/// A decoder may finish its synchronous VideoToolbox callback during a key change or teardown.
/// Fence delivery and report only the first frame back to the UI actor.
private final nonisolated class BoosteroidPresentationEpoch: Sendable {
    private enum State { case waiting, active, invalid }
    private let state = Mutex((phase: State.waiting, lastFrame: ContinuousClock.Instant?.none))
    var lastFrame: ContinuousClock.Instant? {
        state.withLock { $0.lastFrame }
    }

    func submit(_ frame: CVPixelBuffer, to sink: @Sendable (CVPixelBuffer) -> Void) -> Bool {
        state.withLock { state in
            guard state.phase != .invalid else { return false }
            sink(frame)
            let first = state.phase == .waiting
            state = (.active, .now)
            return first
        }
    }

    func invalidate() {
        state.withLock { $0.phase = .invalid }
    }
}
