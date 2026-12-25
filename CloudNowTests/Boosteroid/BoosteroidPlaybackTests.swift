@testable import CloudNow
import Foundation
import GameController
import Synchronization
import Testing

final nonisolated class FixtureSocket: BoosteroidControlSocket {
    private let incoming: AsyncStream<Data>
    private let source: AsyncStream<Data>.Continuation
    let sent = Mutex<[String]>([])

    private let onOpen: @Sendable () async throws -> Void
    private let onSend: @Sendable (String) async throws -> Void

    init(_ messages: [String], onSend: @escaping @Sendable (String) async throws -> Void = { _ in }, open: @escaping @Sendable () async throws -> Void = {}) {
        onOpen = open
        self.onSend = onSend
        (incoming, source) = AsyncStream<Data>.makeStream()
        messages.forEach { source.yield(Data($0.utf8)) }
    }

    func inject(_ message: String) {
        source.yield(Data(message.utf8))
    }

    var messages: [[String: Any]] {
        sent.withLock { $0 }.compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }

    func open() async throws {
        try await onOpen()
    }

    func send(_ text: String) async throws {
        sent.withLock { $0.append(text) }
        try await onSend(text)
    }

    func receive() async throws -> Data {
        var iterator = incoming.makeAsyncIterator()
        guard let next = await iterator.next() else { throw CancellationError() }
        return next
    }

    func close() {
        source.finish()
    }
}

private nonisolated struct FixtureFlow: BoosteroidMediaFlow {
    let packets: [Data]
    let deliveries: MutexCounter
    var beforeExit: @Sendable () async -> Void = {}

    func run(socket _: any BoosteroidControlSocket, receive: @escaping @Sendable (Data) async throws -> Void) async throws {
        for packet in packets {
            try await receive(packet)
            deliveries.increment()
        }
        await beforeExit()
    }
}

private final nonisolated class MutexCounter: Sendable {
    private let count = Mutex(0)
    var value: Int {
        count.withLock { $0 }
    }

    func increment() {
        count.withLock { $0 += 1 }
    }
}

extension BoosteroidIntegrationTests {
    @Test func repeatedAudioCallbacksAndRouteChangesPreserveOutstandingFrames() throws {
        var buffers = BoosteroidAudioBuffers()
        let oldReceipt = buffers.schedule(960)
        let old = try #require(oldReceipt)
        let playedReceipt = buffers.schedule(480)
        let played = try #require(playedReceipt)
        buffers.complete(played)
        buffers.complete(played)
        #expect(buffers.queuedFrames == 960)
        buffers.reset()
        let currentReceipt = buffers.schedule(9600)
        let current = try #require(currentReceipt)
        buffers.complete(old)
        #expect(buffers.queuedFrames == 9600)
        let overflow = buffers.schedule(1)
        #expect(overflow == nil)
        buffers.complete(current)
        #expect(buffers.queuedFrames == 0)
    }

    @MainActor @Test func playsEncryptedFixturesAndReleasesBothLeasesAfterScopedConfirmation() async throws {
        let start = #"{"type":"queues","action":"start","value":{"appId":9,"token":"fixture"}}"#
        let queue = FixtureSocket([start, start])
        let control = FixtureSocket([
            #"{"type":"stream","action":"key","value":"00000000000000000000000000000000"}"#,
            #"{"type":"settings","action":"udpforward","ip":"127.0.0.1","audioport":9001,"videoport":9002}"#,
            #"{"type":"stream","action":"getstatus"}"#,
            #"{"type":"stream","action":"setstatus","value":"{\"codec\":\"H264\",\"proto\":5,\"hdr\":false}"}"#,
        ])
        let allowConfirmation = Mutex(false)
        let details = MutexCounter()
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            case "enqueue": return .init(statusCode: 204)
            case "start": return .init(json: #"{"data":{"sessionId":"owned"}}"#)
            case "details":
                details.increment()
                if details.value == 1 {
                    return .init(json: #"{"data":{"gw":null}}"#)
                }
                return .init(json: #"{"data":{"gw":"fixture.invalid","queryString":"session=owned"}}"#)
            case "last-session":
                if allowConfirmation.withLock({ $0 }) {
                    return .init(json: #"{"data":{"sessionId":"owned","appId":9,"status":"EN"}}"#)
                }
                return .init(statusCode: 503)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let coordinator = CloudSessionCoordinator()
        let suite = "BoosteroidTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let persistence = AppPersistenceStore(preferences: UserDefaultsPreferencesStore(defaults: defaults))
        let source = try TestFixture.data("boosteroid-avc-shards.bin", subdirectory: "Boosteroid")
        let video = stride(from: 0, to: source.count, by: 1420).map { source.subdata(in: $0 ..< $0 + 1420) }
        let encoded = try TestFixture.data("boosteroid-stereo.opuspacket", subdirectory: "Boosteroid")
        let audio = Data([1, 0x22, 0, 0, 0, 1, 0, UInt8(encoded.count >> 8), UInt8(truncatingIfNeeded: encoded.count)]) + encoded
        let audioDeliveries = MutexCounter(), videoDeliveries = MutexCounter()
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "case", gameID: 9, probeGateway: { _ in }),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD,
                                      makeSocket: { $0.path == "/ws" ? queue : control },
                                      makeFlow: { _, port in
                                          port == 9001 ? FixtureFlow(packets: [audio], deliveries: audioDeliveries)
                                              : FixtureFlow(packets: video, deliveries: videoDeliveries)
                                      })
        let surface = VideoSurfaceView()
        player.begin(surface: surface)
        player.begin(surface: surface)
        try await waitUntil { player.stage == .playing && audioDeliveries.value == 1 && videoDeliveries.value == video.count }
        #expect(coordinator.localPeerProvider == .boosteroid)
        #expect(coordinator.serverSession?.serverSessionID == "owned")
        let requests = await rest.requests()
        #expect(requests.filter { $0.url?.lastPathComponent == "start" }.count == 1)
        await player.end()
        #expect(player.stage == .cleanupRequired)
        #expect(coordinator.serverSession?.serverSessionID == "owned")
        #expect(coordinator.localPeerLease == nil)
        #expect(await persistence.boosteroidSession(accountID: "case")?.sessionID == "owned")
        allowConfirmation.withLock { $0 = true }
        await player.end()
        #expect(player.stage == .ended)
        #expect(await persistence.boosteroidSession(accountID: "case") == nil)
        #expect(coordinator.serverSession == nil)
        for provider in [CloudGamingProvider.geForceNow, .xboxCloudGaming] {
            let lease = try coordinator.attachLocalPeer(for: provider)
            coordinator.releaseLocalPeer(lease)
        }
        #expect(control.sent.withLock { $0 }.contains(where: { $0.contains("terminating") }))
        surface.prepareForDismantle()
    }

    @MainActor @Test func nativeActivityPromptRequiresExplicitConfirmationBeforeExpiry() async throws {
        let socket = FixtureSocket([])
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "details": return .init(json: #"{"data":{"gw":"fixture.invalid","queryString":"session=owned"}}"#)
            case "last-session": return .init(json: #"{"data":{"sessionId":"owned","appId":9,"status":"LI"}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: "owned"), accountID: "fixture")
        var deadlines: [AsyncStream<Void>.Continuation] = []
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, probeGateway: { _ in }),
                                      coordinator: CloudSessionCoordinator(), persistence: persistence, mode: .fullHD, recoveryOnly: true,
                                      waitForActivityExpiry: { _ in
                                          let (wait, expiry) = AsyncStream<Void>.makeStream()
                                          deadlines.append(expiry)
                                          for await _ in wait {
                                              break
                                          }
                                      }, makeSocket: { _ in socket })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle(); socket.close() }
        player.begin(surface: surface)
        try await waitUntil { player.canRejoin }
        player.rejoin()
        try await waitUntil { socket.messages.contains { $0["action"] as? String == "page" } }

        let request = #"{"type":"message","action":"activity","time":2}"#
        socket.inject(#"{"type":"message","action":"activity","time":true}"#)
        socket.inject(#"{"type":"message","action":"activity","time":-2}"#)
        socket.inject(#"{"type":"message","action":"warning","time":2}"#)
        socket.inject(request)
        socket.inject(request)
        socket.inject(#"{"type":"settings","action":"progress","value":5}"#)
        try await waitUntil { player.startupProgress == 5 && deadlines.count == 1 }
        let first = try #require(player.activityPrompt)
        #expect(first.displayInterval.upperBound.timeIntervalSince(first.displayInterval.lowerBound) == 120)
        #expect(player.hasLocalControls)
        deadlines[0].finish()
        try await waitUntil { player.activityPrompt == nil }
        #expect(!player.hasLocalControls)
        player.overlay = true
        socket.inject(request)
        try await waitUntil { deadlines.count == 2 }
        let second = try #require(player.activityPrompt)
        player.keepPlaying(first)
        #expect(player.activityPrompt?.id == second.id)
        #expect(!socket.messages.contains { $0["action"] as? String == "activity" })
        player.keepPlaying(second)
        player.keepPlaying(second)
        socket.inject(#"{"type":"stream","action":"getstatus"}"#)
        try await waitUntil { socket.messages.contains { $0["action"] as? String == "status" } }
        let replies = socket.messages.filter { $0["action"] as? String == "activity" }
        #expect(replies.count == 1)
        #expect(replies.first as? [String: String] == ["type": "settings", "action": "activity", "value": "I am here"])
        #expect(player.activityPrompt == nil && player.overlay)
    }

    @MainActor @Test func cancellingAQueuedGameDequeuesWithoutStarting() async throws {
        let queue = FixtureSocket([#"{"type":"queues","action":"state","value":{"appId":9,"position":2}}"#])
        let confirmed = Mutex(false)
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "active-sessions": .init(json: #"{"data":{"active_sessions":0}}"#)
            case "enqueue": .init(statusCode: 204)
            case "dequeue": .init(statusCode: confirmed.withLock { $0 } ? 204 : 202)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let coordinator = CloudSessionCoordinator()
        let suite = "BoosteroidTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let persistence = AppPersistenceStore(preferences: UserDefaultsPreferencesStore(defaults: defaults))
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "queue", gameID: 9),
                                      coordinator: coordinator, persistence: persistence,
                                      mode: .fullHD, makeSocket: { _ in queue })
        let surface = VideoSurfaceView()
        player.begin(surface: surface)
        try await waitUntil { player.stage == .queued(2) }
        await player.end()
        #expect(player.stage == .cleanupRequired)
        #expect(await persistence.hasPendingBoosteroidSession())
        confirmed.withLock { $0 = true }
        #expect(player.canCancelAccountQueue)
        await player.endAccountQueue()
        #expect(coordinator.serverSession == nil)
        #expect(await !persistence.hasPendingBoosteroidSession())
        #expect(await rest.requests().compactMap { $0.url?.lastPathComponent } == ["active-sessions", "enqueue", "dequeue", "dequeue"])
        surface.prepareForDismantle()
    }

    @MainActor @Test func expiredQueueCredentialRenewsWithoutRepeatingDequeueUntilNextEnd() async throws {
        let queue = FixtureSocket([#"{"type":"queues","action":"added","value":{"appId":9,"position":2}}"#])
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "active-sessions": .init(json: #"{"data":{"active_sessions":0}}"#)
            case "enqueue": .init(statusCode: 204)
            case "dequeue": .init(statusCode: request.value(forHTTPHeaderField: "Authorization") == "rotated" ? 204 : 401)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: CloudSessionCoordinator(), persistence: persistence, mode: .fullHD,
                                      renewTokens: { _ in .init(accessToken: "rotated", refreshToken: nil, userData: nil) }, makeSocket: { _ in queue })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.stage == .queued(2) }
        await player.end()
        #expect(player.stage == .cleanupRequired)
        #expect(await rest.requests().filter { $0.url?.lastPathComponent == "dequeue" }.count == 1)
        #expect(player.canCancelAccountQueue)
        await player.endAccountQueue()
        #expect(player.stage == .ended)
        #expect(await !persistence.hasPendingBoosteroidSession())
    }

    @MainActor @Test func silentQueueTimesOutWithoutStartingAndCanBeWithdrawn() async throws {
        let queue = FixtureSocket([#"{"type":"queues","action":"start","value":{"appId":8,"token":"foreign"}}"#])
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "active-sessions": .init(json: #"{"data":{"active_sessions":0}}"#)
            case "enqueue", "dequeue": .init(statusCode: 204)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let coordinator = CloudSessionCoordinator()
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, queueSilenceTimeout: .milliseconds(50), makeSocket: { _ in queue })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.stage == .cleanupRequired }
        #expect(player.launchDiagnostic == "queue/admission · URL -1001")
        #expect(player.canCancelAccountQueue)
        await player.end()
        #expect(player.stage == .cleanupRequired)
        #expect(await rest.requests().allSatisfy { $0.url?.lastPathComponent != "dequeue" })
        await player.endAccountQueue()
        #expect(player.stage == .ended)
        #expect(await rest.requests().compactMap { $0.url?.lastPathComponent } == ["active-sessions", "enqueue", "dequeue"])
    }

    @MainActor @Test func lateEnqueueAfterCancelTimeoutRequiresAccountConfirmation() async throws {
        let (gate, resume) = AsyncStream<Void>.makeStream()
        let delayedReply = Task { for await _ in gate {
            break
        } }
        defer { resume.finish() }
        let enqueuing = Mutex(false)
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            case "enqueue":
                enqueuing.withLock { $0 = true }
                await delayedReply.value
                return .init(statusCode: 204)
            case "dequeue": return .init(statusCode: 204)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let store = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let coordinator = CloudSessionCoordinator()
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: coordinator, persistence: store, mode: .fullHD, cleanupTimeout: .milliseconds(300),
                                      makeSocket: { _ in FixtureSocket([#"{"type":"queues","action":"state","value":{"appId":9,"position":1}}"#]) })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { enqueuing.withLock { $0 } }
        await player.end()
        #expect(player.stage == .cleanupRequired)
        resume.finish()
        try await waitUntil { player.canCancelAccountQueue }
        await player.endFromRecovery()
        let lease = try #require(coordinator.serverSession)
        #expect(await !coordinator.endServerSessionUsingProvider(lease, forProviderSwitch: true))
        #expect(await store.hasPendingBoosteroidSession())
        #expect(await rest.requests().allSatisfy { $0.url?.lastPathComponent != "dequeue" })
        await player.endAccountQueue()
        #expect(await rest.requests().filter { $0.url?.lastPathComponent == "dequeue" }.count == 1)
        #expect(player.stage == .ended)
    }

    @MainActor @Test(arguments: ["resize", "button", "stick"])
    func fullControlBufferStillFlushesGamepadReleases(overflow: String) async throws {
        let devices = (0 ..< 4).map { _ in GCController.withExtendedGamepad() }
        let ids = [7, 19, 3, 11]
        let (gate, resume) = AsyncStream<Void>.makeStream()
        let blocked = Mutex(false)
        let socket = FixtureSocket([]) { message in
            if message.contains("screenSize"), !blocked.withLock({ $0 }) {
                blocked.withLock { $0 = true }
                for await _ in gate {
                    break
                }
            }
        }
        var failed = false
        let native = BoosteroidNativeTransport(socket: socket, mode: .fullHD, present: { _ in }, menu: {}, ready: {},
                                               failure: { _ in failed = true }, controllers: { devices })
        let running = Task { try? await native.run() }
        defer { resume.finish(); native.stop(); running.cancel() }
        socket.inject(#"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5}}"#)
        try await waitUntil { socket.messages.filter { $0["action"] as? String == "connected" }.count == 4 }
        socket.inject(#"{"type":"controller","action":"connected","name":"1","id":true}"#)
        for index in devices.indices.reversed() {
            let pad = try #require(devices[index].extendedGamepad)
            pad.buttonA.setValue(1)
            pad.leftThumbstick.setValueForXAxis(index.isMultiple(of: 2) ? 0.75 : -0.75, yAxis: 0)
            socket.inject(#"{"type":"controller","action":"connected","name":"\#(index + 1)","id":\#(ids[index])}"#)
        }
        try await waitUntil { socket.messages.filter { $0["axes"] as? Int == 0 }.count == 4 }
        native.requestSize(.fullHD)
        try await waitUntil { blocked.withLock { $0 } }
        for _ in 0 ..< 512 {
            native.requestSize(.fullHD)
        }
        #expect(!failed)
        if overflow == "resize" {
            native.requestSize(.fullHD)
        } else {
            let pad = try #require(devices[0].extendedGamepad)
            if overflow == "button" {
                pad.buttonA.setValue(0)
            }
            // Both releases can arrive in a single sample before shutdown runs.
            pad.leftThumbstick.setValueForXAxis(0, yAxis: 0)
            pad.valueChangedHandler?(pad, pad.leftThumbstick)
        }
        try await waitUntil { failed }
        let stopped = native.stop()
        resume.finish()
        await stopped.value
        let messages = socket.messages
        for (index, id) in ids.enumerated() {
            let sent = messages.filter { $0["id"] as? Int == id }
            let stick = index.isMultiple(of: 2) ? 24575 : -24575
            #expect(sent.filter { $0["button"] as? Int == 0 }.compactMap { $0["value"] as? Int } == [1, 0])
            #expect(sent.filter { $0["axes"] as? Int == 0 }.compactMap { $0["value"] as? Int } == [stick, 0])
            #expect(sent.filter { $0["action"] as? String == "disconnected" }.count == 1)
            #expect(sent.last?["action"] as? String == "disconnected")
        }
    }

    @MainActor @Test func stalledControlWriterIsCancelledDuringShutdown() async throws {
        let sending = Mutex(false), cancelled = Mutex(false)
        let socket = FixtureSocket([]) { _ in
            sending.withLock { $0 = true }
            do { try await Task.sleep(for: .seconds(30)) } catch {
                cancelled.withLock { $0 = true }
                throw error
            }
        }
        let native = BoosteroidNativeTransport(socket: socket, mode: .fullHD, present: { _ in }, menu: {}, ready: {}, failure: { _ in })
        let running = Task { try? await native.run() }
        try await waitUntil { sending.withLock { $0 } }
        let stopped = native.stop()
        try await waitUntil { cancelled.withLock { $0 } }
        await stopped.value
        await running.value
    }

    @MainActor @Test(arguments: [("Cross", "triangle.circle"), ("A", "y.circle")])
    func extendedGamepadRegistersAndSendsOnlyAcknowledgedInput(southButtonName: String, northButtonSymbol: String) async throws {
        let device = GCController.withExtendedGamepad()
        let pad = try #require(device.extendedGamepad)
        pad.buttonA.localizedName = southButtonName
        pad.buttonY.sfSymbolsName = northButtonSymbol
        var localSymbol: String?
        let socket = FixtureSocket([])
        let native = BoosteroidNativeTransport(socket: socket, mode: .fullHD, present: { _ in }, menu: {}, ready: {}, failure: { _ in },
                                               keyboardSymbolChanged: { localSymbol = $0 }, controllers: { [device] })
        let running = Task { try? await native.run() }
        defer { native.stop(); running.cancel() }
        try await waitUntil { socket.messages.contains { $0["action"] as? String == "page" } }
        #expect(!socket.messages.contains { $0["action"] as? String == "connected" })
        socket.inject(#"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5}}"#)
        try await waitUntil { socket.messages.contains { $0["id"] as? Int == 0 && $0["action"] as? String == "connected" && $0["name"] as? String == "1" } }
        let registrations = socket.messages.filter { $0["action"] as? String == "connected" }
        #expect(registrations.map { $0 as NSDictionary } == [["type": "controller", "action": "connected", "name": "1", "id": 0] as NSDictionary])
        pad.buttonA.setValue(1)
        socket.inject(#"{"type":"controller","action":"connected","name":"99","id":99}"#)
        socket.inject(#"{"type":"stream","action":"getstatus"}"#)
        try await waitUntil { socket.messages.contains { $0["action"] as? String == "status" } }
        #expect(localSymbol == nil)
        #expect(!socket.messages.contains { $0["action"] as? String == "button" })
        socket.inject(#"{"type":"controller","action":"connected","name":"1","id":7}"#)
        try await waitUntil { socket.messages.contains { $0["button"] as? Int == 0 && $0["value"] as? Int == 1 } }
        #expect(localSymbol == northButtonSymbol)
        pad.buttonY.sfSymbolsName = "square.circle"
        NotificationCenter.default.post(name: .GCControllerUserCustomizationsDidChange, object: device)
        #expect(localSymbol == "square.circle")
        native.setOverlay(true)
        try await waitUntil { socket.messages.contains { $0["button"] as? Int == 0 && $0["value"] as? Int == 0 } }
        let buttons = socket.messages.filter { $0["action"] as? String == "button" }
        let expected = [1, 0].map { ["type": "controller", "action": "button", "button": 0, "id": 7, "value": $0] as NSDictionary }
        #expect(buttons.map { $0 as NSDictionary } == expected)
        native.setOverlay(false)
        pad.buttonB.setValue(1)
        pad.valueChangedHandler?(pad, pad.buttonB)
        try await waitUntil { socket.messages.contains { $0["button"] as? Int == 1 && $0["value"] as? Int == 1 } }
        await native.stop().value
        #expect(socket.messages.contains { $0["button"] as? Int == 1 && $0["value"] as? Int == 0 })
        #expect(socket.messages.last?["action"] as? String == "disconnected")
        #expect(localSymbol == nil)
    }

    @MainActor @Test func lostStartReconcilesOnlyAfterANewTerminalSessionAndZeroActive() async throws {
        let queue = FixtureSocket([#"{"type":"queues","action":"start","value":{"appId":9,"token":"fixture"}}"#])
        let ended = Mutex(false)
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            case "enqueue": return .init(statusCode: 204)
            case "last-session":
                if ended.withLock({ $0 }) {
                    return .init(json: #"{"data":{"sessionId":"new","appId":9,"status":"EN"}}"#)
                }
                return .init(statusCode: 404)
            case "start": throw URLError(.networkConnectionLost)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let coordinator = CloudSessionCoordinator()
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "lost-start", gameID: 9),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, makeSocket: { _ in queue })
        let surface = VideoSurfaceView()
        player.begin(surface: surface)
        try await waitUntil { player.stage == .cleanupRequired }
        await player.end()
        #expect(player.stage == .cleanupRequired)
        #expect(coordinator.serverSession?.provider == .boosteroid)
        ended.withLock { $0 = true }
        await player.end()
        #expect(player.stage == .ended)
        #expect(coordinator.serverSession == nil)
        let writes = await rest.requests().filter { $0.httpMethod == "POST" }.compactMap { $0.url?.lastPathComponent }
        #expect(writes == ["enqueue", "start"])
        surface.prepareForDismantle()
    }

    @MainActor @Test func providerDirectedLegacyStartUsesNumericIDAndBindsReturnedSession() async throws {
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            case "enqueue": return .init(statusCode: 400, json: #"{"error_code":340006}"#)
            case "possibility": return .init(json: #"{"data":{"possibility":1}}"#)
            case "last-session": return .init(json: #"{"data":{"sessionId":"legacy","appId":9,"status":"EN"}}"#)
            case "start":
                #expect(request.url?.path == "/api/v1/streaming/session/start")
                #expect(try JSONDecoder().decode([String: Int].self, from: #require(request.httpBody)) == ["id": 9])
                return .init(json: #"{"data":{"url":"https://fixture.invalid/?session=legacy"}}"#)
            case "details": return .init(json: #"{"data":{"sessionId":"foreign","queryString":"signed","gw":"fixture.invalid"}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let coordinator = CloudSessionCoordinator()
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, makeSocket: { _ in FixtureSocket([]) })
        let surface = VideoSurfaceView()
        player.begin(surface: surface)
        try await waitUntil { player.stage == .cleanupRequired }
        #expect(coordinator.serverSession?.serverSessionID == "legacy")
        #expect(coordinator.localPeerLease == nil)
        await player.end()
        #expect(player.stage == .ended)
        surface.prepareForDismantle()
    }

    @MainActor @Test(arguments: [true, false])
    func rejectedStartWithdrawsOnlyTheQueueAndKeepsTheProviderReason(withdrawn: Bool) async throws {
        let queue = FixtureSocket([#"{"type":"queues","action":"start","value":{"appId":9,"token":"ticket"}}"#])
        let canWithdraw = Mutex(withdrawn)
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "active-sessions": .init(json: #"{"data":{"active_sessions":0}}"#)
            case "enqueue": .init(statusCode: 204)
            case "last-session": .init(json: #"{"data":null}"#)
            case "start": .init(statusCode: 422, json: #"{"error_code":12345}"#)
            case "dequeue": .init(statusCode: canWithdraw.withLock { $0 } ? 204 : 503)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let coordinator = CloudSessionCoordinator()
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, makeSocket: { _ in queue })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.stage == (withdrawn ? .failed : .cleanupRequired) }
        #expect(player.launchDiagnostic == "start/v2 · HTTP 422 · 12345")
        if !withdrawn {
            #expect(player.endDiagnostic == "dequeue · HTTP 503")
            #expect(player.ownsRecovery(accountID: "fixture", gameID: 9, coordinator: coordinator))
            #expect(await persistence.boosteroidSession(accountID: "fixture")?.awaitingStart == false)
            canWithdraw.withLock { $0 = true }
            #expect(player.canCancelAccountQueue)
            await player.endAccountQueue()
            #expect(player.stage == .ended)
        }
        #expect(coordinator.serverSession == nil)
        #expect(await !persistence.hasPendingBoosteroidSession())
        let writes = await rest.requests().filter { $0.httpMethod == "POST" }.compactMap { $0.url?.lastPathComponent }
        #expect(writes == (withdrawn ? ["enqueue", "start", "dequeue"] : ["enqueue", "start", "dequeue", "dequeue"]))
    }

    @MainActor @Test(arguments: [true, false])
    func lostWithdrawalDuringCancellationRequiresExplicitQueueRetry(background: Bool) async throws {
        let (gate, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        let attempts = MutexCounter()
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            case "enqueue": return .init(statusCode: 204)
            case "last-session": return .init(json: #"{"data":null}"#)
            case "start": return .init(statusCode: 422)
            case "dequeue":
                attempts.increment()
                if attempts.value == 1 {
                    for await _ in gate {}
                    throw URLError(.networkConnectionLost)
                }
                return .init(statusCode: 204)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let store = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: CloudSessionCoordinator(), persistence: store, mode: .fullHD,
                                      makeSocket: { _ in FixtureSocket([#"{"type":"queues","action":"start","value":{"appId":9,"token":"ticket"}}"#]) })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { attempts.value == 1 }
        let cancel = Task {
            if background {
                await player.didEnterBackground()
            } else {
                await player.end()
            }
        }
        try await waitUntil { player.stage == .ending }
        resume.finish()
        await cancel.value
        #expect(player.canCancelAccountQueue)
        #expect(await store.boosteroidSession(accountID: "fixture")?.awaitingStart == false)
        await player.endFromRecovery()
        #expect(attempts.value == 1)
        await player.endAccountQueue()
        #expect(attempts.value == 2 && player.stage == .ended)
        #expect(await !store.hasPendingBoosteroidSession())
    }

    @MainActor @Test func staleUnidentifiedStartNeedsExplicitAbsenceAndZeroCount() async throws {
        let empty = Mutex(false)
        let count = Mutex(1)
        let rest = RecordingHTTPTransport { request, _ in
            #expect(request.httpMethod == "GET")
            switch request.url?.lastPathComponent {
            case "last-session": return .init(statusCode: 404)
            case "live": return .init(json: empty.withLock { $0 } ? #"{"data":null}"# : #"{"data":{}}"#)
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":\#(count.withLock { $0 })}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let coordinator = CloudSessionCoordinator()
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: nil, awaitingStart: true, startSubmittedAt: Date(timeIntervalSinceNow: -120)), accountID: "fixture")
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, recoveryOnly: true)
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.stage == .cleanupRequired }
        await player.end()
        #expect(player.stage == .cleanupRequired)
        empty.withLock { $0 = true }
        await player.end()
        #expect(player.stage == .cleanupRequired)
        count.withLock { $0 = 0 }
        await player.end()
        #expect(player.stage == .ended)
        #expect(coordinator.serverSession == nil)
        #expect(await !persistence.hasPendingBoosteroidSession())
    }

    @MainActor @Test func coldRecoveryChecksAnOwnedTerminalSessionWithoutAllocating() async throws {
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: "owned"), accountID: "fixture")
        let coordinator = CloudSessionCoordinator()
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "last-session": .init(json: #"{"data":{"sessionId":"owned","appId":9,"status":"EN"}}"#)
            case "active-sessions": .init(json: #"{"data":{"active_sessions":0}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, recoveryOnly: true)
        let surface = VideoSurfaceView()
        player.begin(surface: surface)
        try await waitUntil { player.stage == .cleanupRequired }
        #expect(await rest.requests().isEmpty)
        #expect(await persistence.hasPendingBoosteroidSession())
        await player.end()
        #expect(player.stage == .ended)
        #expect(await !persistence.hasPendingBoosteroidSession())
        #expect(await rest.requests().compactMap { $0.url?.lastPathComponent } == ["last-session", "active-sessions"])
        surface.prepareForDismantle()
    }

    @MainActor @Test(arguments: [false, true])
    func rejoinAfterReturningToLibraryKeepsTheSameVMDuringSaveLoading(stalls: Bool) async throws {
        let control = FixtureSocket([
            #"{"type":"stream","action":"key","value":"00000000000000000000000000000000"}"#,
            #"{"type":"settings","action":"udpforward","ip":"127.0.0.1","audioport":9001,"videoport":9002}"#,
        ])
        let ended = Mutex(false)
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "last-session":
                let status = ended.withLock { $0 } ? "EN" : "LI"
                return .init(json: #"{"data":{"sessionId":"owned","appId":9,"status":"\#(status)"}}"#)
            case "details":
                #expect(request.url?.query == "session=owned")
                return .init(json: #"{"data":{"gw":"fixture.invalid","queryString":"session=owned"}}"#)
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let source = try TestFixture.data("boosteroid-avc-shards.bin", subdirectory: "Boosteroid")
        let video = stride(from: 0, to: source.count, by: 1420).map { source.subdata(in: $0 ..< $0 + 1420) }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: "owned"), accountID: "fixture")
        let coordinator = CloudSessionCoordinator()
        let delivered = MutexCounter()
        var deadlines: [AsyncStream<Void>.Continuation] = []
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, probeGateway: { _ in }),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, recoveryOnly: true,
                                      waitForFrameProgress: {
                                          let (wait, deadline) = AsyncStream<Void>.makeStream()
                                          deadlines.append(deadline)
                                          for await _ in wait {
                                              break
                                          }
                                      }, makeSocket: { _ in control }, makeFlow: { _, port in FixtureFlow(packets: port == 9002 ? video : [], deliveries: delivered) })
        let original = VideoSurfaceView()
        player.begin(surface: original)
        try await waitUntil { player.canRejoin }
        original.prepareForDismantle()
        let returned = VideoSurfaceView()
        defer { returned.prepareForDismantle() }
        player.begin(surface: returned)
        player.rejoin()
        player.rejoin()
        try await waitUntil { deadlines.count == 1 }
        control.inject(#"{"type":"settings","action":"progress","value":10}"#)
        try await waitUntil { deadlines.count == 2 }
        control.inject(#"{"type":"settings","action":"progress","value":40.8}"#)
        try await waitUntil { deadlines.count == 3 }
        for ignored in ["40", "15", "101", "true"] {
            control.inject(#"{"type":"settings","action":"progress","value":\#(ignored)}"#)
        }
        control.inject(#"{"type":"stream","action":"getstatus"}"#)
        try await waitUntil { control.messages.contains { $0["action"] as? String == "status" } }
        #expect(player.startupProgress == 40)
        #expect(deadlines.count == 3)
        if stalls {
            deadlines.last?.finish()
            try await waitUntil { player.stage == .cleanupRequired }
            #expect(player.canRejoin)
        } else {
            control.inject(#"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5}}"#)
            try await waitUntil { player.stage == .playing && deadlines.count == 4 && delivered.value == video.count }
            deadlines.last?.finish()
            // If frame two arrived during the first observation window, only the next window is silent.
            try await waitUntil { player.canRejoin || deadlines.count == 5 }
            if deadlines.count == 5 {
                deadlines.last?.finish()
                try await waitUntil { player.canRejoin }
            }
            #expect(player.launchDiagnostic == "native/stream · URL -1001")
        }
        #expect(player.startupProgress == nil)
        #expect(coordinator.serverSession?.serverSessionID == "owned")
        ended.withLock { $0 = true }
        await player.end()
        #expect(player.stage == .ended)
        #expect(await rest.requests().filter { $0.httpMethod == "POST" }.compactMap { $0.url?.lastPathComponent } == ["details"])
    }

    @MainActor @Test(arguments: [true, false])
    func rejoinCannotAttachToAnotherGameOrReplaceAnOwnedVM(otherGame: Bool) async throws {
        let rest = RecordingHTTPTransport { request, _ in
            #expect(request.httpMethod == "GET" && request.url?.lastPathComponent == "last-session")
            let app = otherGame ? 10 : 9
            return .init(json: #"{"data":{"appId":\#(app),"sessionId":"other","status":"LI"}}"#)
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let record = BoosteroidSessionRecord(appID: 9, sessionID: otherGame ? nil : "owned", awaitingStart: otherGame, startSubmittedAt: Date())
        await persistence.saveBoosteroidSession(record, accountID: "fixture")
        let coordinator = CloudSessionCoordinator()
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, recoveryOnly: true)
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.canRejoin }
        player.rejoin()
        try await waitUntil { player.stage == .cleanupRequired && player.launchDiagnostic != nil }
        #expect(coordinator.localPeerLease == nil)
        #expect(await persistence.boosteroidSession(accountID: "fixture")?.sessionID == record.sessionID)
        #expect(await rest.requests().count == 1)
    }

    @MainActor @Test func recoveredQueueCanBeWithdrawnExplicitlyAfterTheOriginalSocketIsGone() async throws {
        let ack = Mutex(false)
        let rest = RecordingHTTPTransport { request, _ in
            #expect(request.url?.lastPathComponent == "dequeue")
            return .init(statusCode: ack.withLock { $0 } ? 204 : 202)
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: nil), accountID: "fixture")
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: CloudSessionCoordinator(), persistence: persistence, mode: .fullHD, recoveryOnly: true)
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.canCancelAccountQueue }
        #expect(!player.canRejoin)
        await player.endAccountQueue()
        #expect(player.stage == .cleanupRequired)
        ack.withLock { $0 = true }
        await player.endAccountQueue()
        #expect(player.stage == .ended && !player.canCancelAccountQueue)
        #expect(await !persistence.hasPendingBoosteroidSession())
    }

    @MainActor @Test(arguments: [true, false])
    func absentKnownVMRequiresScopedGoneAndRepeatedEmptyObservations(hasLiveHistoryRoute: Bool) async throws {
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "last-session": return .init(statusCode: 404)
            case "details":
                #expect(request.url?.query == "session=owned")
                return .init(statusCode: 410)
            case "live": return hasLiveHistoryRoute ? .init(json: #"{"data":null}"#) : .init(statusCode: 404)
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: "owned", startSubmittedAt: Date(timeIntervalSinceNow: -120)), accountID: "fixture")
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: CloudSessionCoordinator(), persistence: persistence, mode: .fullHD, recoveryOnly: true)
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.canRejoin }
        await player.endFromRecovery()
        #expect(player.stage == .ended)
        #expect(await rest.requests().filter { $0.url?.lastPathComponent == "live" }.count == 2)
        #expect(await !persistence.hasPendingBoosteroidSession())
    }

    @MainActor @Test(arguments: [false, true])
    func stalledCleanupKeepsOwnershipAndCanConfirmOnRetry(stallPong: Bool) async throws {
        let terminal = Mutex(false)
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "last-session":
                if terminal.withLock({ $0 }) {
                    return .init(json: #"{"data":{"sessionId":"owned","appId":9,"status":"EN"}}"#)
                }
                if !stallPong {
                    try await Task.sleep(for: .seconds(30))
                }
                return .init(json: #"{"data":{"sessionId":"owned","appId":9,"status":"LI"}}"#)
            case "finish": return .init(statusCode: 405)
            case "details": return .init(json: #"{"data":{"gw":"fixture.invalid","queryString":"session=owned"}}"#)
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: "owned"), accountID: "fixture")
        let coordinator = CloudSessionCoordinator()
        let socket = FixtureSocket([], open: { try await BoosteroidSocket.waitForPong { _ in } })
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, probeGateway: { _ in }),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, recoveryOnly: true,
                                      cleanupTimeout: .milliseconds(300), makeSocket: { _ in socket })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.canRejoin }
        async let first: Void = player.endFromRecovery()
        try await waitUntil { player.stage == .ending }
        await player.end()
        await first
        #expect(player.canRejoin)
        #expect(player.endDiagnostic == (stallPong ? "terminate" : "last-session") + " · " + L10n.text("provider_sync_timed_out"))
        #expect(coordinator.serverSession?.serverSessionID == "owned")
        #expect(await persistence.boosteroidSession(accountID: "fixture")?.sessionID == "owned")
        terminal.withLock { $0 = true }
        await player.endFromRecovery()
        #expect(player.stage == .ended)
        #expect(coordinator.serverSession == nil)
        #expect(await !persistence.hasPendingBoosteroidSession())
        #expect(socket.messages.isEmpty)
        #expect(await rest.requests().filter { $0.url?.lastPathComponent == "details" }.count == (stallPong ? 1 : 0))
    }

    @MainActor @Test func confirmedRemoteEndWaitsForLocalDrainWithoutRepeatingTermination() async throws {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let blocked = Task { for await _ in gate {} }
        defer { release.finish() }
        let mediaCount = MutexCounter()
        let control = FixtureSocket([
            #"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5}}"#,
            #"{"type":"stream","action":"key","value":"00000000000000000000000000000000"}"#,
            #"{"type":"settings","action":"udpforward","ip":"127.0.0.1","audioport":9001,"videoport":9002}"#,
        ])
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "details": .init(json: #"{"data":{"gw":"fixture.invalid","queryString":"session=owned"}}"#)
            case "last-session": .init(json: #"{"data":{"sessionId":"owned","appId":9,"status":"EN"}}"#)
            case "active-sessions": .init(json: #"{"data":{"active_sessions":0}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: "owned"), accountID: "fixture")
        let coordinator = CloudSessionCoordinator()
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, probeGateway: { _ in }),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, cleanupTimeout: .milliseconds(300),
                                      makeSocket: { _ in control }, makeFlow: { _, _ in
                                          FixtureFlow(packets: [], deliveries: mediaCount) { mediaCount.increment(); await blocked.value }
                                      })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { mediaCount.value == 2 }
        await player.end()
        #expect(player.stage == .cleanupRequired && !player.canRejoin)
        #expect(player.endDiagnostic == "native/close · " + L10n.text("provider_sync_timed_out"))
        #expect(coordinator.serverSession?.serverSessionID == "owned")
        #expect(await persistence.hasPendingBoosteroidSession())
        release.finish()
        await player.endFromRecovery()
        #expect(player.stage == .ended)
        #expect(await !persistence.hasPendingBoosteroidSession())
        #expect(control.messages.filter { $0["action"] as? String == "terminating" }.count == 1)
        #expect(await rest.requests().filter { $0.url?.lastPathComponent == "last-session" }.count == 1)
    }

    @MainActor @Test(arguments: [false, true])
    func cancelDuringStartConfirmsTheReturnedSessionAfterTheTerminationSocketCloses(lateStart: Bool) async throws {
        let (pending, releaseStart) = AsyncStream<Void>.makeStream()
        defer { releaseStart.finish() }
        let startReply = Task { for await _ in pending {
            break
        } }
        let starting = Mutex(false)
        let terminal = Mutex(false)
        let confirmationReads = MutexCounter()
        let queue = FixtureSocket([#"{"type":"queues","action":"start","value":{"appId":9,"token":"admitted"}}"#])
        let control = FixtureSocket([]) { message in
            #expect(message == #"{"type":"settings","action":"terminating"}"#)
            terminal.withLock { $0 = true }
            throw URLError(.networkConnectionLost)
        }
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            case "enqueue": return .init(statusCode: 204)
            case "start":
                starting.withLock { $0 = true }
                await startReply.value
                return .init(json: #"{"data":{"sessionId":"owned"}}"#)
            case "last-session":
                if terminal.withLock({ $0 }) {
                    confirmationReads.increment()
                    if !lateStart, confirmationReads.value == 1 {
                        return .init(statusCode: 503)
                    }
                    return .init(json: #"{"data":{"appId":9,"sessionId":"owned","status":"en"}}"#)
                }
                return .init(json: #"{"data":null}"#)
            case "details":
                #expect(request.url?.query == "session=owned")
                return .init(json: #"{"data":{"gw":"fixture.invalid","queryString":"fixture=signed"}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let coordinator = CloudSessionCoordinator()
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, probeGateway: { _ in }),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD,
                                      cleanupTimeout: lateStart ? .milliseconds(300) : .seconds(20), makeSocket: { $0.path == "/ws" ? queue : control })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { starting.withLock { $0 } }
        let ending = Task { await player.end() }
        try await waitUntil { player.stage == .ending }
        if lateStart {
            await ending.value
            #expect(player.stage == .cleanupRequired && !player.canRejoin)
            #expect(await persistence.boosteroidSession(accountID: "fixture")?.awaitingStart == true)
            releaseStart.yield(())
            try await waitUntil { player.canRejoin }
            #expect(await persistence.boosteroidSession(accountID: "fixture")?.sessionID == "owned")
            await player.endFromRecovery()
        } else {
            releaseStart.yield(())
            await ending.value
        }
        #expect(player.stage == .ended)
        #expect(coordinator.serverSession == nil)
        #expect(coordinator.localPeerLease == nil)
        #expect(await !persistence.hasPendingBoosteroidSession())
        #expect(control.sent.withLock { $0.count } == 1)
        let writes = await rest.requests().filter { $0.httpMethod == "POST" }.compactMap { $0.url?.lastPathComponent }
        #expect(writes == ["enqueue", "start", "details"])
    }

    @MainActor func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), deadline > .now {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition())
    }
}
