@testable import CloudNow
import Foundation
import Synchronization
import Testing

extension BoosteroidIntegrationTests {
    @MainActor @Test func detachedRecoverySurvivesHomeAndHonorsExplicitProviderChoice() async throws {
        let rest = RecordingHTTPTransport { _, _ in Issue.record("Backgrounding detached recovery must not contact the VM"); throw BoosteroidError.invalidResponse }
        let store = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let record = BoosteroidSessionRecord(appID: 9, sessionID: "owned", startSubmittedAt: Date(timeIntervalSince1970: 1000))
        await store.saveBoosteroidSession(record, accountID: "fixture")
        #expect(await store.shouldRestoreBoosteroidRecovery())
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: CloudSessionCoordinator(), persistence: store, mode: .fullHD, recoveryOnly: true)
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        await player.didEnterBackground()
        try await waitUntil { player.canRejoin }
        await player.didEnterBackground()
        #expect(player.canRejoin && player.stage == .cleanupRequired)
        for (index, provider) in ([nil, .geForceNow, .xboxCloudGaming, .boosteroid] as [CloudGamingProvider?]).enumerated() {
            await store.saveSelectedCloudGamingProvider(provider, generation: UInt64(index + 1))
            #expect(await store.shouldRestoreBoosteroidRecovery() == (provider == .boosteroid))
        }
        #expect(await store.boosteroidSession(accountID: "fixture") == record)
        #expect(await rest.requests().isEmpty)
    }

    @MainActor @Test(arguments: ["last-session", "details", "native"])
    func cancellingRejoinKeepsTheRecordedSession(blockedAt: String) async throws {
        let (gate, resume) = AsyncStream<Void>.makeStream()
        let delayedReply = Task { for await _ in gate {
            break
        } }
        let waiting = Mutex(false)
        let rest = RecordingHTTPTransport { request, _ in
            let path = request.url?.lastPathComponent
            if path == blockedAt {
                waiting.withLock { $0 = true }
                await delayedReply.value
            }
            switch path {
            case "last-session": return .init(json: #"{"data":{"sessionId":"owned","appId":9,"status":"LI"}}"#)
            case "details": return .init(json: #"{"data":{"gw":"fixture.invalid","queryString":"session=owned"}}"#)
            default: Issue.record("Unexpected mutation during Rejoin"); throw BoosteroidError.invalidResponse
            }
        }
        let socket = FixtureSocket([])
        let coordinator = CloudSessionCoordinator()
        let store = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let record = BoosteroidSessionRecord(appID: 9, sessionID: "owned", startSubmittedAt: Date(timeIntervalSince1970: 1000))
        await store.saveBoosteroidSession(record, accountID: "fixture")
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, probeGateway: { _ in }),
                                      coordinator: coordinator, persistence: store, mode: .fullHD, recoveryOnly: true, makeSocket: { _ in socket })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle(); resume.finish() }
        player.begin(surface: surface)
        try await waitUntil { player.canRejoin }
        player.rejoin()
        try await waitUntil { waiting.withLock { $0 } || !socket.messages.isEmpty }
        #expect(player.stage == .rejoining)
        player.cancelRejoin()
        #expect(player.canRejoin)
        resume.finish()
        await delayedReply.value
        #expect(await store.boosteroidSession(accountID: "fixture") == record)
        #expect(coordinator.serverSession?.serverSessionID == "owned" && coordinator.localPeerLease == nil)
        #expect(!socket.messages.contains { $0["action"] as? String == "terminating" })
        #expect(player.stage == .cleanupRequired)
    }

    @MainActor @Test(arguments: [CloudGamingProvider.geForceNow, .xboxCloudGaming], [false, true])
    func leavingFailedSignInReleasesOnlyTheLocalRecoveryLease(provider: CloudGamingProvider, duringEnd: Bool) async throws {
        let (gate, resume) = AsyncStream<Void>.makeStream()
        defer { resume.finish() }
        let checking = Mutex(false)
        let rest = RecordingHTTPTransport { request, _ in
            if request.url?.lastPathComponent == "last-session" {
                checking.withLock { $0 = true }
                for await _ in gate {}
                return .init(statusCode: 403)
            }
            if request.url?.lastPathComponent == "sync" {
                return .init(json: #"{"data":{"access_token":"approved","refresh_token":"renew"}}"#)
            }
            #expect(request.url?.lastPathComponent == "user")
            return .init(statusCode: 503)
        }
        let store = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        let coordinator = CloudSessionCoordinator()
        await store.saveBoosteroidSession(.init(appID: 9, sessionID: "owned"), accountID: "fixture")
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: coordinator, persistence: store, mode: .fullHD, recoveryOnly: true)
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.canRejoin }
        let model = BoosteroidAccountModel(api: .init(transport: rest), persistence: store)
        let end = Task {
            if duringEnd {
                await player.endFromRecovery()
            }
        }
        if duringEnd {
            try await waitUntil { checking.withLock { $0 } }
        }
        model.beginLogin()
        try await waitUntil { model.phase == .failed }
        model.leaveLogin(sessions: coordinator)
        if duringEnd {
            #expect(coordinator.isEndingServerSession && coordinator.serverSession != nil)
            resume.finish()
            await end.value
            try await waitUntil { coordinator.serverSession == nil }
        }
        #expect(await rest.requests().filter { $0.url?.lastPathComponent == "last-session" }.count == (duringEnd ? 1 : 0))
        #expect(coordinator.switchRequirement(to: provider) == .allowed)
        let lease = try coordinator.reserveServerSession(provider: provider, serverSessionID: "another-game")
        let peer = try coordinator.attachLocalPeer(for: provider)
        #expect(await store.boosteroidSession(accountID: "fixture")?.sessionID == "owned")
        coordinator.releaseLocalPeer(peer)
        coordinator.endServerSession(lease)
    }

    @MainActor @Test(arguments: ["ended", "stillLive", "replacement", "replyLost", "switch"])
    func explicitEndAfterDisconnectFinishesOnlyTheRecordedLiveVM(scenario: String) async throws {
        let finishWrites = Mutex(0)
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "last-session":
                let id = scenario == "replacement" ? "other" : "owned"
                let status = finishWrites.withLock { $0 } > 0 && scenario != "stillLive" ? "EN" : "LI"
                return .init(json: #"{"data":{"sessionId":"\#(id)","appId":9,"status":"\#(status)"}}"#)
            case "finish":
                #expect(request.httpMethod == "POST")
                #expect(request.url?.path == "/api/v1/streaming/session/finish")
                let body = try #require(request.httpBody)
                #expect(try JSONDecoder().decode([String: String].self, from: body) == ["sessionId": "owned"])
                finishWrites.withLock { $0 += 1 }
                if scenario == "replyLost" {
                    throw URLError(.timedOut)
                }
                return .init(statusCode: 202)
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: "owned"), accountID: "fixture")
        let coordinator = CloudSessionCoordinator()
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, recoveryOnly: true,
                                      makeSocket: { _ in Issue.record("Detached End should target the recorded VM through REST"); return FixtureSocket([]) })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.canRejoin }
        if scenario == "switch" {
            let lease = try #require(coordinator.serverSession)
            #expect(await coordinator.endServerSessionUsingProvider(lease, forProviderSwitch: true))
            #expect(coordinator.switchRequirement(to: .geForceNow) == .allowed)
        } else {
            await player.endFromRecovery()
        }
        let ended = scenario == "ended" || scenario == "replyLost" || scenario == "switch"
        #expect(player.stage == (ended ? .ended : .cleanupRequired))
        #expect(await persistence.hasPendingBoosteroidSession() == !ended)
        #expect(finishWrites.withLock { $0 } == (scenario == "replacement" ? 0 : 1))
    }

    @MainActor @Test(arguments: [nil, "candidate"] as [String?], [BoosteroidPlayer.RecoveryAction.rejoin, .end])
    func recoveredStartCannotAdoptAnotherClientsGame(previousID: String?, action: BoosteroidPlayer.RecoveryAction) async throws {
        let liveID = Mutex("candidate")
        let rest = RecordingHTTPTransport { request, _ in
            #expect(request.httpMethod == "GET" && request.url?.lastPathComponent == "last-session")
            return .init(json: #"{"data":{"sessionId":"\#(liveID.withLock { $0 })","appId":9,"status":"LI"}}"#)
        }
        let record = BoosteroidSessionRecord(appID: 9, sessionID: nil, awaitingStart: true, previousSessionID: previousID,
                                             observedStartBaseline: previousID != nil, startSubmittedAt: Date())
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(record, accountID: "fixture")
        let coordinator = CloudSessionCoordinator()
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: coordinator, persistence: persistence, mode: .fullHD, gameName: "Fixture Game", recoveryOnly: true)
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.canRejoin }
        await player.end()
        #expect(player.recoveryTarget == nil)
        switch action {
        case .rejoin: player.rejoin()
        case .end: await player.endFromRecovery()
        }
        try await waitUntil { player.recoveryTarget != nil }
        let candidate = try #require(player.recoveryTarget)
        #expect(candidate.sessionID == "candidate" && candidate.action == action)
        #expect(player.recoveryGameLabel == "Fixture Game")
        #expect(await persistence.boosteroidSession(accountID: "fixture") == record)
        liveID.withLock { $0 = "replacement" }
        await player.confirmRecoveryTarget(candidate)
        try await waitUntil { player.stage == .cleanupRequired && player.recoveryTarget == nil }
        #expect(await persistence.boosteroidSession(accountID: "fixture") == record)
        #expect(coordinator.localPeerLease == nil)
        #expect(await rest.requests().count == 3)
    }

    @MainActor @Test(arguments: [BoosteroidPlayer.RecoveryAction.rejoin, .end])
    func confirmingDiscoveredSessionUsesOnlyThatVM(action: BoosteroidPlayer.RecoveryAction) async throws {
        let expectsFinish = action == .end
        let ended = Mutex(false)
        let socket = FixtureSocket([]) { text in
            if text.contains("terminating") {
                ended.withLock { $0 = true }
            }
        }
        let rest = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "last-session":
                let status = ended.withLock { $0 } ? "EN" : "LI"
                return .init(json: #"{"data":{"sessionId":"candidate","appId":9,"status":"\#(status)"}}"#)
            case "finish":
                #expect(expectsFinish)
                #expect(try JSONDecoder().decode([String: String].self, from: #require(request.httpBody)) == ["sessionId": "candidate"])
                ended.withLock { $0 = true }
                return .init(statusCode: 204)
            case "details":
                #expect(request.url?.query == "session=candidate")
                return .init(json: #"{"data":{"sessionId":"candidate","gw":"fixture.invalid","queryString":"session=candidate"}}"#)
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: nil, awaitingStart: true, startSubmittedAt: Date()), accountID: "fixture")
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, probeGateway: { _ in }),
                                      coordinator: CloudSessionCoordinator(), persistence: persistence, mode: .fullHD, recoveryOnly: true, makeSocket: { _ in socket })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.canRejoin }
        switch action {
        case .rejoin: player.rejoin()
        case .end: await player.endFromRecovery()
        }
        try await waitUntil { player.recoveryTarget != nil }
        let target = try #require(player.recoveryTarget)
        #expect(socket.messages.isEmpty)
        await player.confirmRecoveryTarget(target)
        if action == .rejoin {
            try await waitUntil { socket.messages.contains { $0["action"] as? String == "page" } }
            #expect(await persistence.boosteroidSession(accountID: "fixture")?.sessionID == "candidate")
            await player.end()
        }
        #expect(player.stage == .ended)
        #expect(socket.messages.filter { $0["action"] as? String == "terminating" }.count == (action == .end ? 0 : 1))
        #expect(await !persistence.hasPendingBoosteroidSession())
    }

    @MainActor @Test(arguments: ["state", "start"])
    func restoredSameTitleQueueRequiresExplicitAccountCancellation(action: String) async throws {
        let event = #"{"type":"queues","action":"\#(action)","value":{"appId":9,"token":"ticket","position":1}}"#
        let rest = RecordingHTTPTransport { request, _ in
            #expect(request.url?.lastPathComponent == "dequeue")
            return .init(statusCode: 204)
        }
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil)
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: nil), accountID: "fixture")
        let player = BoosteroidPlayer(allocation: .init(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9),
                                      coordinator: CloudSessionCoordinator(), persistence: persistence, mode: .fullHD, recoveryOnly: true,
                                      makeSocket: { _ in FixtureSocket([event]) })
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle() }
        player.begin(surface: surface)
        try await waitUntil { player.canCancelAccountQueue }
        await player.end()
        await player.endFromRecovery()
        #expect(player.canCancelAccountQueue)
        #expect(await rest.requests().isEmpty)
        #expect(await persistence.hasPendingBoosteroidSession())
        await player.endAccountQueue()
        #expect(player.stage == .ended)
        #expect(await rest.requests().count == 1)
    }
}
