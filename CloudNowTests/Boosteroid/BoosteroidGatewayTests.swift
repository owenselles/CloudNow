@testable import CloudNow
import Foundation
import Synchronization
import Testing

extension BoosteroidIntegrationTests {
    @Test(arguments: [true, false])
    func gatewayFailureDoesNotSendTheTicketToAnotherSource(assigned: Bool) async throws {
        let rest = RecordingHTTPTransport { request, _ in
            #expect(request.url?.lastPathComponent == "details")
            return .init(json: assigned ? #"{"data":{"gw":"https://assigned.invalid:8443","queryString":"s=a%2Bb%3D"}}"# : #"{"data":{"queryString":"ticket"}}"#)
        }
        let hosts = Mutex<[String]>([])
        let allocation = BoosteroidAllocation(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, measureGateway: { url in
            hosts.withLock { $0.append(url.host ?? "") }
            throw URLError(.cannotConnectToHost)
        })
        let start = BoosteroidAllocation.Start(sessionId: "owned", gateways: [.init(address: "start.invalid", priority: true)])
        await #expect(throws: URLError(.cannotConnectToHost)) {
            try await allocation.controlURL(for: start, width: 1920, height: 1080)
        }
        #expect(hosts.withLock { $0 } == [assigned ? "assigned.invalid" : "start.invalid"])
        #expect(await rest.requests().count == 1)
    }

    @Test func directoryIsUsedOnlyForEmptySourcesAndSecondaryOnlyStartsImmediately() async throws {
        let rest = RecordingHTTPTransport { _, index in
            if index == 0 {
                return .init(json: #"{"data":{"gw":null,"sessionId":"owned","queryString":"s=a%2Bb%3D"}}"#)
            }
            return .init(json: #"{"data":[{"address":"https://only.invalid:8443","priority":false},{"address":"only.invalid:8443","priority":false}]}"#)
        }
        let allocation = BoosteroidAllocation(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, measureGateway: { url in
            #expect(url.absoluteString == "wss://only.invalid:8443/?s=a%2Bb%3D&ping=1")
            return .milliseconds(5)
        })
        let start = BoosteroidAllocation.Start(sessionId: "owned", gateways: [])
        let plan = try await allocation.gatewayPlan(for: start, width: 1920, height: 1080)
        #expect(plan.source == .directory && plan.priority.isEmpty && plan.secondary.count == 1)
        let urls = try await allocation.rankedGateways(plan, priority: false)
        #expect(urls.first?.port == 8443)
        #expect(await rest.requests().compactMap { $0.url?.lastPathComponent } == ["details", "gateways"])
    }

    @Test func rollingPoolReachesTheNinthRouteAndKeepsProviderOrderForTies() async throws {
        let rest = RecordingHTTPTransport { _, _ in .init(json: #"{"data":{"queryString":"ticket"}}"#) }
        let counts = Mutex((active: 0, peak: 0, total: 0))
        let allocation = BoosteroidAllocation(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, measureGateway: { url in
            counts.withLock {
                $0.active += 1
                $0.peak = max($0.peak, $0.active)
                $0.total += 1
            }
            defer { counts.withLock { $0.active -= 1 } }
            try await Task.sleep(for: .milliseconds(5))
            switch url.host {
            case "g9.invalid": return .milliseconds(1)
            case "g1.invalid": return .zero
            case "g2.invalid": return .milliseconds(-1)
            default: return .milliseconds(30)
            }
        })
        let candidates = (1 ... 9).map { BoosteroidAllocation.Start.Gateway(address: "g\($0).invalid", priority: true) }
        let start = BoosteroidAllocation.Start(sessionId: "owned", gateways: candidates + [.init(address: "g9.invalid", priority: false)])
        let plan = try await allocation.gatewayPlan(for: start, width: 1920, height: 1080)
        #expect(plan.secondary.isEmpty)
        let urls = try await allocation.rankedGateways(plan, priority: true)
        #expect(urls.compactMap(\.host) == ["g9.invalid", "g3.invalid", "g4.invalid", "g5.invalid", "g6.invalid", "g7.invalid", "g8.invalid"])
        let observed = counts.withLock { $0 }
        #expect(observed.total == 9 && observed.peak <= 8 && observed.active == 0)
    }

    @Test func tierDeadlineKeepsSuccessfulRoutesAndCancelsOutstandingProbes() async throws {
        let rest = RecordingHTTPTransport { _, _ in .init(json: #"{"data":{"queryString":"ticket"}}"#) }
        let cancelled = Mutex(false)
        let allocation = BoosteroidAllocation(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, measureGateway: { url in
            if url.host == "slow.invalid" {
                defer { cancelled.withLock { $0 = Task.isCancelled } }
                try await Task.sleep(for: .seconds(15))
            }
            return .milliseconds(10)
        }, tierTimeout: .milliseconds(150))
        let start = BoosteroidAllocation.Start(sessionId: "owned", gateways: [.init(address: "slow.invalid", priority: true), .init(address: "fast.invalid", priority: true)])
        let url = try await allocation.controlURL(for: start, width: 1920, height: 1080)
        #expect(url.host == "fast.invalid")
        #expect(cancelled.withLock { $0 })
    }

    @MainActor @Test func gatewayProbeIgnoresUnrelatedStaleAndDuplicateReplies() async throws {
        let socket = FixtureSocket([#"{"type":"settings","action":"progress","value":10}"#, #"{"type":"settings","action":"pong","value":0}"#])
        let probe = Task { try await BoosteroidSocket.probe(socket: socket, samples: 2) }
        defer { probe.cancel() }
        try await waitUntil { socket.messages.count == 1 }
        let first = try #require(socket.messages.first?["value"] as? Int64)
        socket.inject(#"{"type":"message","action":"pong","value":\#(first)}"#)
        socket.inject(#"{"type":"settings","action":"ping","value":\#(first)}"#)
        try await waitUntil { socket.messages.count == 2 }
        let second = try #require(socket.messages.last?["value"] as? Int64)
        #expect(second > first)
        socket.inject(#"{"type":"settings","action":"pong","value":\#(first)}"#)
        socket.inject(#"{"type":"settings","action":"pong","value":"\#(second)"}"#)
        #expect(try await probe.value > .zero)
    }

    @MainActor @Test func unansweredGatewayProbeTimesOutAndCancellationCannotReturnAWinningRoute() async throws {
        let unrelated = FixtureSocket([#"{"type":"message","action":"warning"}"#, #"{"type":"settings","action":"pong","value":true}"#])
        await #expect(throws: URLError(.timedOut)) {
            try await BoosteroidSocket.probe(socket: unrelated, timeout: .milliseconds(60))
        }
        let socket = FixtureSocket([])
        let probe = Task { try await BoosteroidSocket.probe(socket: socket) }
        try await waitUntil { socket.messages.count == 1 }
        probe.cancel()
        socket.inject(#"{"type":"settings","action":"pong"}"#)
        await #expect(throws: CancellationError.self) { try await probe.value }
    }
}

extension BoosteroidIntegrationTests {
    enum RouteChoice: CaseIterable { case connect, countdown, terminate, startupFailover, cancelRejoin }

    @MainActor @Test(arguments: RouteChoice.allCases)
    func gatewayFallbackStaysOnTheRecordedVM(choice: RouteChoice) async throws {
        let ended = Mutex(false)
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "details":
                #expect(request.url?.query == "session=owned")
                return .init(json: #"{"data":{"queryString":"s=fixture","sessionId":"owned"}}"#)
            case "gateways":
                return .init(json: #"{"data":[{"address":"first.invalid","priority":true},{"address":"second.invalid","priority":true},{"address":"other.invalid","priority":false}]}"#)
            case "last-session":
                let status = ended.withLock { $0 } ? "EN" : "LI"
                return .init(json: #"{"data":{"sessionId":"owned","appId":9,"status":"\#(status)"}}"#)
            case "finish":
                #expect(try JSONDecoder().decode([String: String].self, from: #require(request.httpBody)) == ["sessionId": "owned"])
                ended.withLock { $0 = true }
                return .init(statusCode: 204)
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            default: Issue.record("Gateway retries must not enqueue or allocate"); throw BoosteroidError.invalidResponse
            }
        }
        let probes = Mutex<[String]>([])
        let opens = Mutex<[String]>([])
        let allocation = BoosteroidAllocation(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, measureGateway: { url in
            probes.withLock { $0.append(url.host ?? "") }
            if url.host == "other.invalid" {
                return .milliseconds(1)
            }
            guard choice == .startupFailover else { throw URLError(.cannotConnectToHost) }
            return url.host == "first.invalid" ? .milliseconds(10) : .milliseconds(20)
        })
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: "owned"), accountID: "fixture")
        let coordinator = CloudSessionCoordinator()
        let (clock, advance) = AsyncStream<Void>.makeStream()
        defer { advance.finish() }
        let control = FixtureSocket([]) { message in
            if message.contains("terminating") {
                ended.withLock { $0 = true }
            }
        }
        let player = BoosteroidPlayer(allocation: allocation, coordinator: coordinator, persistence: persistence, mode: .fullHD, recoveryOnly: true,
                                      waitForGatewayChoice: { for await _ in clock {
                                          return
                                      } }, makeSocket: { url in
                                          opens.withLock { $0.append(url.host ?? "") }
                                          if url.host == "first.invalid" {
                                              return FixtureSocket([#"{"type":"settings","action":"terminating"}"#])
                                          }
                                          return control
                                      })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.canRejoin }
        player.rejoin()
        if choice != .startupFailover {
            try await waitUntil { player.gatewayPrompt != nil }
            let prompt = try #require(player.gatewayPrompt)
            #expect(prompt.interval.upperBound.timeIntervalSince(prompt.interval.lowerBound) == 20)
            #expect(probes.withLock { $0.sorted() } == ["first.invalid", "second.invalid"])
            #expect(opens.withLock { $0.isEmpty })
            switch choice {
            case .connect: player.connectAlternate(prompt)
            case .countdown: advance.yield()
            case .terminate: await player.endAtGatewayPrompt(prompt)
            case .cancelRejoin:
                player.cancelRejoin()
                player.connectAlternate(prompt)
                advance.yield()
                #expect(player.canRejoin)
                #expect(coordinator.serverSession?.serverSessionID == "owned")
                #expect(await persistence.hasPendingBoosteroidSession())
                #expect(!ended.withLock { $0 })
                await player.endFromRecovery()
            case .startupFailover: break
            }
        }
        if choice == .terminate || choice == .cancelRejoin {
            #expect(opens.withLock { $0.isEmpty })
            #expect(!probes.withLock { $0.contains("other.invalid") })
        } else {
            try await waitUntil { control.messages.contains { $0["action"] as? String == "page" } }
            #expect(player.gatewayPrompt == nil)
            #expect(coordinator.serverSession?.serverSessionID == "owned")
            let expected = choice == .startupFailover ? ["first.invalid", "second.invalid"] : ["other.invalid"]
            #expect(opens.withLock { $0 } == expected)
            #expect(probes.withLock { $0.contains("other.invalid") } == (choice != .startupFailover))
            await player.end()
        }
        #expect(player.stage == .ended)
        #expect(coordinator.serverSession == nil && coordinator.localPeerLease == nil)
        #expect(await !persistence.hasPendingBoosteroidSession())
        let writes = await rest.requests().filter { $0.httpMethod == "POST" }.compactMap { $0.url?.lastPathComponent }
        #expect(writes == (choice == .terminate || choice == .cancelRejoin ? ["details", "finish"] : ["details"]))
    }
}

private nonisolated struct DroppingGateway: BoosteroidControlSocket {
    var failWrite = false
    let socket = FixtureSocket([
        #"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5}}"#,
        #"{"type":"stream","action":"key","value":"00000000000000000000000000000000"}"#,
        #"{"type":"settings","action":"udpforward","ip":"127.0.0.1","audioport":9001,"videoport":9002}"#,
    ])

    func open() async throws {}
    func close() {
        socket.close()
    }

    func send(_ text: String) async throws {
        try await socket.send(text)
        if failWrite, text.contains("bitrate_max") {
            throw URLError(.networkConnectionLost)
        }
    }

    func receive() async throws -> Data {
        let data = try await socket.receive()
        if data.isEmpty {
            throw URLError(.networkConnectionLost)
        }
        return data
    }
}

private nonisolated struct GatewayVideo: BoosteroidMediaFlow {
    let frames: [Data]
    func run(socket _: any BoosteroidControlSocket, receive: @escaping @Sendable (Data) async throws -> Void) async throws {
        for frame in frames {
            try await receive(frame)
        }
    }
}

extension BoosteroidIntegrationTests {
    @MainActor @Test(arguments: [true, false], [true, false])
    func midGameConnectionLossRefreshesTheSameLiveLeaseAtMostOnce(stillLive: Bool, writerFirst: Bool) async throws {
        let lookups = Mutex(0)
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "details":
                #expect(request.url?.query == "session=owned")
                let number = lookups.withLock { $0 += 1; return $0 }
                return .init(json: #"{"data":{"gw":"g\#(number).invalid","sessionId":"owned","queryString":"s=fixture"}}"#)
            case "last-session":
                if !stillLive {
                    return .init(statusCode: 404)
                }
                return .init(json: #"{"data":{"sessionId":"owned","appId":9,"status":"LI"}}"#)
            default: Issue.record("Reconnection must not mutate any session"); throw BoosteroidError.invalidResponse
            }
        }
        let source = try TestFixture.data("boosteroid-avc-shards.bin", subdirectory: "Boosteroid")
        let frames = stride(from: 0, to: source.count, by: 1420).map { source.subdata(in: $0 ..< $0 + 1420) }
        let first = DroppingGateway(failWrite: writerFirst), second = DroppingGateway()
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: "owned"), accountID: "fixture")
        let coordinator = CloudSessionCoordinator()
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, probeGateway: { _ in }),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD,
                                      qualityDefaults: defaults,
                                      makeSocket: { $0.host == "g1.invalid" ? first : second },
                                      makeFlow: { _, port in GatewayVideo(frames: port == 9002 ? frames : []) })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.stage == .playing }
        let lease = coordinator.serverSession?.id
        #expect(player.applyQuality(.init(37), size: .fullHD))
        #expect(defaults.integer(forKey: BoosteroidBitrate.preferenceKey) == 37)
        if !writerFirst {
            first.socket.inject("")
        }
        try await waitUntil { player.stage == .rejoining }
        #expect(first.socket.messages.contains { $0["action"] as? String == "bitrate_max" } || !writerFirst)
        if stillLive {
            try await waitUntil { player.stage == .playing && !second.socket.messages.isEmpty }
            second.socket.inject(#"{"type":"stream","action":"getstatus"}"#)
            try await waitUntil {
                second.socket.messages.contains { ($0["params"] as? [String: Any])?["bitrate_max"] as? Int == 37_000_000 }
            }
            second.socket.inject("")
        }
        try await waitUntil { player.canRejoin }
        #expect(coordinator.serverSession?.id == lease && coordinator.serverSession?.serverSessionID == "owned")
        #expect(await persistence.hasPendingBoosteroidSession())
        let reads = await rest.requests().compactMap { $0.url?.lastPathComponent }
        #expect(reads == (stillLive ? ["details", "last-session", "details"] : ["details", "last-session"]))
        player.releaseIdleRecovery()
    }
}
