@testable import CloudNow
import Foundation
import Security
import Synchronization
import Testing

private final nonisolated class BoosteroidTestCredentials: SecureCredentialStore {
    let bytes = Mutex<Data?>(nil)
    let rejectWrites = Mutex(false)

    func load() throws -> Data {
        guard let data = bytes.withLock({ $0 }) else { throw KeychainService.KeychainError.loadFailed(errSecItemNotFound) }
        return data
    }

    func save(_ data: Data) throws {
        if rejectWrites.withLock({ $0 }) {
            throw BoosteroidError.invalidResponse
        }
        bytes.withLock { $0 = data }
    }

    func delete() throws {
        bytes.withLock { $0 = nil }
    }
}

extension BoosteroidIntegrationTests {
    @MainActor @Test func changedAccountCannotSelectPreviousLibraryWhileRefreshFails() async throws {
        let switched = Mutex(false)
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil, boosteroidCredentialStore: BoosteroidTestCredentials())
        let transport = RecordingHTTPTransport { request, _ in
            let second = switched.withLock { $0 }
            switch request.url?.lastPathComponent {
            case "sync": return .init(json: #"{"data":{"access_token":"\#(second ? "new" : "old")","refresh_token":"renew"}}"#)
            case "user":
                if second, request.value(forHTTPHeaderField: "Authorization") == "old" {
                    return .init(statusCode: 503)
                }
                return .init(json: #"{"data":{"id":\#(second ? 2 : 1)}}"#)
            case "installed": return second ? .init(statusCode: 503) : .init(json: #"{"data":[{"id":11,"name":"First account game"}]}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let model = BoosteroidAccountModel(api: .init(transport: transport), persistence: persistence)
        model.beginLogin()
        try await waitUntil { model.games.count == 1 }
        switched.withLock { $0 = true }
        model.restore()
        try await waitUntil { model.phase == .failed }
        model.beginLogin()
        try await waitUntil { model.account?.id == "2" && model.hasError }
        #expect(model.phase == .library && model.games.isEmpty)
    }

    @MainActor @Test func coldRestoreUsesRotatedCredentialsAndChecksIdentityBeforeLoadingLibrary() async throws {
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil, boosteroidCredentialStore: BoosteroidTestCredentials())
        let previous = BoosteroidCredential(accountID: "42", refreshToken: "old", authorizationData: "fixture-context")
        try await persistence.saveBoosteroidCredential(previous, resetGeneration: persistence.boosteroidResetGeneration())
        let transport = RecordingHTTPTransport { request, index in
            if index == 0 {
                #expect(request.url?.lastPathComponent == "refresh-token")
                #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
                #expect(request.value(forHTTPHeaderField: "Authorization-Data") == nil)
                let fields = try JSONSerialization.jsonObject(with: #require(request.httpBody)) as? [String: Any]
                #expect(fields?["refresh_token"] as? String == "old")
                #expect(fields?["client_id"] as? Int == 6)
                return .init(json: #"{"data":{"access_token":"renewed","refresh_token":"rotated","expires_in":"2030-01-02 10:15:00"}}"#)
            }
            #expect(request.value(forHTTPHeaderField: "Authorization") == "renewed")
            #expect(request.value(forHTTPHeaderField: "Authorization-Data") == "fixture-context")
            if index == 1 {
                #expect(request.url?.lastPathComponent == "user")
                return .init(json: #"{"data":{"id":42}}"#)
            }
            #expect(request.url?.lastPathComponent == "installed")
            return .init(json: #"{"data":[{"id":9,"name":"Game"}]}"#)
        }
        let model = BoosteroidAccountModel(api: .init(transport: transport), persistence: persistence)
        model.restore()
        try await waitUntil { model.games.count == 1 }
        #expect(model.account?.id == "42")
        #expect(try await persistence.loadBoosteroidCredential()?.refreshToken == "rotated")
        #expect(await transport.requests().count == 3)
    }

    @MainActor @Test func freshModelsRestoreAnApprovedAccountAndSurviveAnInterruptedRotation() async throws {
        let keychain = BoosteroidTestCredentials()
        let expired = Mutex(false)
        let failIdentity = Mutex(true)
        let transport = RecordingHTTPTransport { request, _ in
            switch request.url?.lastPathComponent {
            case "sync": return .init(json: #"{"data":{"access_token":"initial","refresh_token":"first","user_data":"context"}}"#)
            case "user":
                #expect(request.value(forHTTPHeaderField: "Authorization-Data") == "context")
                switch request.value(forHTTPHeaderField: "Authorization") {
                case "initial" where expired.withLock { $0 }: return .init(statusCode: 401)
                case "new-access" where failIdentity.withLock { $0 }: return .init(statusCode: 503)
                case "initial", "new-access": return .init(json: #"{"data":{"id":42}}"#)
                default: throw BoosteroidError.invalidResponse
                }
            case "installed": return .init(json: #"{"data":[{"id":9,"name":"Fixture game"}]}"#)
            case "refresh-token":
                let fields = try JSONSerialization.jsonObject(with: #require(request.httpBody)) as? [String: Any]
                #expect(fields?["refresh_token"] as? String == "first")
                return .init(json: #"{"data":{"access_token":"new-access","refresh_token":"rotated"}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        func reopen() -> (BoosteroidAccountModel, AppPersistenceStore) {
            let store = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil, boosteroidCredentialStore: keychain)
            return (BoosteroidAccountModel(api: .init(transport: transport), persistence: store), store)
        }
        let (login, _) = reopen()
        login.beginLogin()
        try await waitUntil { login.games.count == 1 }
        await login.deactivateForInactiveProvider()
        let (resumed, _) = reopen()
        resumed.restore()
        try await waitUntil { resumed.games.count == 1 }
        #expect(resumed.account?.id == "42")
        #expect(await transport.requests().compactMap { $0.url?.lastPathComponent } == ["sync", "user", "installed", "user", "installed"])
        expired.withLock { $0 = true }
        let (interrupted, store) = reopen()
        interrupted.restore()
        try await waitUntil { interrupted.phase == .failed }
        #expect(interrupted.accountDiagnostic == "user · HTTP 503")
        #expect(interrupted.account == nil)
        #expect(try await store.loadBoosteroidCredential()?.pendingRenewal?.refreshToken == "rotated")
        failIdentity.withLock { $0 = false }
        let (restored, newStore) = reopen()
        restored.restore()
        try await waitUntil { restored.games.count == 1 }
        #expect(restored.account?.id == "42")
        let record = try #require(try await newStore.loadBoosteroidCredential())
        #expect(record.accessToken == "new-access" && record.refreshToken == "rotated" && record.pendingRenewal == nil)
        #expect(await transport.requests().filter { $0.url?.lastPathComponent == "refresh-token" }.count == 1)
    }

    @MainActor @Test func libraryRefreshAndEndShareOneRenewalAndOnlyRetryReads() async throws {
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil, boosteroidCredentialStore: BoosteroidTestCredentials())
        let expired = Mutex(false)
        let (signal, continuation) = AsyncStream<Void>.makeStream()
        let awaitingRefresh = Mutex(false)
        let rejected = Mutex(0)
        let transport = RecordingHTTPTransport { request, _ in
            let old = request.value(forHTTPHeaderField: "Authorization") == "old"
            if expired.withLock({ $0 }), old {
                rejected.withLock { $0 += 1 }
                return .init(statusCode: 401)
            }
            switch request.url?.lastPathComponent {
            case "sync": return .init(json: #"{"data":{"access_token":"old","refresh_token":"renew"}}"#)
            case "user": return .init(json: #"{"data":{"id":42}}"#)
            case "installed": return .init(json: #"{"data":[{"id":9,"name":"Game"}]}"#)
            case "last-session": return .init(json: #"{"data":{"appId":9,"sessionId":"owned","status":"EN"}}"#)
            case "active-sessions": return .init(json: #"{"data":{"active_sessions":0}}"#)
            case "refresh-token":
                awaitingRefresh.withLock { $0 = true }
                for await _ in signal {
                    break
                }
                return .init(json: #"{"data":{"access_token":"new","refresh_token":"rotated"}}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let model = BoosteroidAccountModel(api: .init(transport: transport), persistence: persistence)
        model.beginLogin()
        try await waitUntil { model.games.count == 1 }
        await persistence.saveBoosteroidSession(.init(appID: 9, sessionID: "owned"), accountID: "42")
        let coordinator = CloudSessionCoordinator()
        let player = try #require(model.makePlayer(gameID: 9, coordinator: coordinator, mode: .fullHD, recoveryOnly: true))
        let surface = VideoSurfaceView()
        defer { surface.prepareForDismantle(); continuation.finish() }
        player.begin(surface: surface)
        try await waitUntil { player.stage == .cleanupRequired }
        let reopened = BoosteroidAccountModel(api: .init(transport: transport), persistence: persistence)
        reopened.restore()
        try await waitUntil { reopened.games.count == 1 }
        #expect(reopened.makePlayer(gameID: 9, coordinator: coordinator, mode: .fullHD, recoveryOnly: true) === player)
        expired.withLock { $0 = true }
        reopened.refreshLibrary()
        try await waitUntil { awaitingRefresh.withLock { $0 } }
        let anotherModel = BoosteroidAccountModel(api: .init(transport: transport), persistence: persistence)
        anotherModel.restore()
        let ending = Task { await player.end() }
        try await waitUntil { rejected.withLock { $0 } >= 3 }
        continuation.yield(())
        await ending.value
        try await waitUntil { !reopened.loading && anotherModel.games.count == 1 }
        #expect(player.stage == .ended && !reopened.hasError)
        #expect(await !persistence.hasPendingBoosteroidSession())
        #expect(try await persistence.loadBoosteroidCredential()?.refreshToken == "rotated")
        #expect(await transport.requests().filter { $0.httpMethod == "POST" }.compactMap { $0.url?.lastPathComponent } == ["sync", "refresh-token"])
    }

    @Test(arguments: [
        StubbedHTTPResponse(statusCode: 401),
        StubbedHTTPResponse(statusCode: 422),
        StubbedHTTPResponse(statusCode: 202, json: #"{"data":{"access_token":"early","refresh_token":"early"}}"#),
        StubbedHTTPResponse(json: #"{"data":null}"#),
        StubbedHTTPResponse(json: #"{"data":{"access_token":"partial"}}"#),
    ])
    func qrWaitsForCompleteApproval(_ pending: StubbedHTTPResponse) async throws {
        let code = UUID()
        let transport = RecordingHTTPTransport { _, index in
            index == 0 ? pending : .init(json: #"{"data":{"access_token":"approved","refresh_token":"renewable"}}"#)
        }
        let api = BoosteroidAPI(transport: transport)
        #expect(try await api.poll(code: code) == nil)
        #expect(try await api.poll(code: code)?.refreshToken == "renewable")
        let requests = await transport.requests()
        #expect(requests.count == 2)
        for request in requests {
            let fields = try JSONSerialization.jsonObject(with: #require(request.httpBody)) as? [String: Any]
            #expect(fields?["auth-code"] as? String == code.uuidString.lowercased())
        }
    }

    @Test func qrRetriesNetworkLossAndPropagatesCancellation() async throws {
        let transport = RecordingHTTPTransport { _, index in
            throw URLError(index == 0 ? .cannotFindHost : .cancelled)
        }
        let api = BoosteroidAPI(transport: transport)
        let code = UUID()
        #expect(try await api.poll(code: code) == nil)
        await #expect(throws: URLError(.cancelled)) { try await api.poll(code: code) }
    }

    @MainActor @Test func rejectedRenewalIdentityAndFailedKeychainReplacementRetainSavedAccount() async throws {
        for mismatchedIdentity in [false, true] {
            let store = BoosteroidTestCredentials()
            let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil, boosteroidCredentialStore: store)
            let original = BoosteroidCredential(accountID: "stored", refreshToken: "old", authorizationData: "metadata")
            try await persistence.saveBoosteroidCredential(original, resetGeneration: persistence.boosteroidResetGeneration())
            store.rejectWrites.withLock { $0 = !mismatchedIdentity }
            let transport = RecordingHTTPTransport { request, _ in
                switch request.url?.lastPathComponent {
                case "refresh-token":
                    return .init(json: #"{"data":{"access_token":"renewed","refresh_token":"new"}}"#)
                case "user":
                    #expect(request.value(forHTTPHeaderField: "Authorization-Data") == "metadata")
                    let id = mismatchedIdentity ? "different" : "stored"
                    return .init(json: #"{"data":{"id":"\#(id)"}}"#)
                default: throw BoosteroidError.invalidResponse
                }
            }
            let model = BoosteroidAccountModel(api: .init(transport: transport), persistence: persistence)
            model.restore()
            try await waitUntil { model.phase == .failed }
            #expect(model.account == nil)
            #expect(try await persistence.loadBoosteroidCredential() == original)
            #expect(await transport.requests().count == (mismatchedIdentity ? 2 : 1))
        }
    }

    @MainActor @Test func replacedChallengeCannotPublishAnEarlierAccount() async throws {
        let persistence = AppPersistenceStore(preferences: CredentialResetTestPreferences(), cacheDirectory: nil, boosteroidCredentialStore: BoosteroidTestCredentials())
        let (release, signal) = AsyncStream<Void>.makeStream()
        let reachedFirst = Mutex(false)
        let transport = RecordingHTTPTransport { request, index in
            switch request.url?.lastPathComponent {
            case "sync":
                if index == 0 {
                    reachedFirst.withLock { $0 = true }
                    for await _ in release {
                        break
                    }
                    return .init(json: #"{"data":{"access_token":"late","refresh_token":"old"}}"#)
                }
                return .init(json: #"{"data":{"access_token":"latest","refresh_token":"new"}}"#)
            case "user":
                let account = request.value(forHTTPHeaderField: "Authorization") ?? ""
                return .init(json: #"{"data":{"id":"\#(account)"}}"#)
            case "installed": return .init(json: #"{"data":[{"id":2,"name":"Game"}]}"#)
            default: throw BoosteroidError.invalidResponse
            }
        }
        let model = BoosteroidAccountModel(api: .init(transport: transport), persistence: persistence)
        model.beginLogin()
        try await waitUntil { reachedFirst.withLock { $0 } }
        model.beginLogin()
        signal.yield(())
        signal.finish()
        try await waitUntil { model.games.count == 1 }
        #expect(model.account?.id == "latest")
        #expect(try await persistence.loadBoosteroidCredential()?.refreshToken == "new")
        let syncs = await transport.requests().filter { $0.url?.lastPathComponent == "sync" }
        #expect(syncs.count == 2)
        #expect(syncs.first?.httpBody != syncs.last?.httpBody)
    }

    @Test func adapterDescribesPersistentSingleAccountAndRefreshableCatalog() {
        let adapter = BoosteroidCapabilityAdapter()
        #expect(adapter.provider == .boosteroid)
        #expect(adapter.capabilities.availability == .supported(.available))
        #expect(adapter.capabilities.account == .supported(.init(maximumAccounts: 1, persistsSignIn: true)))
    }
}
