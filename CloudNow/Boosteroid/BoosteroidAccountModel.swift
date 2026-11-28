import Foundation
import Observation

@MainActor
@Observable
final class BoosteroidAccountModel: CloudGamingProviderModeLifecycle {
    enum Phase: Equatable {
        case restoring, signedOut, polling(UUID), library, failed
    }

    private(set) var phase = Phase.restoring
    private(set) var requiresRecovery = false
    private(set) var pendingGameID: Int?
    private(set) var account: BoosteroidAccount?
    private(set) var games: [BoosteroidGame] = []
    private(set) var loading = false
    private(set) var hasError = false
    private(set) var tokens: BoosteroidTokens?
    private var credential: BoosteroidCredential?
    private var accountOperation = "keychain"
    private(set) var accountDiagnostic: String?
    @ObservationIgnored private let api: BoosteroidAPI
    @ObservationIgnored private let persistence: AppPersistenceStore
    @ObservationIgnored private var renewal: (id: UUID, credential: BoosteroidCredential, generation: UInt64, task: Task<BoosteroidCredential, Error>)?
    @ObservationIgnored private var operation: Task<Void, Never>?

    init(api: BoosteroidAPI = BoosteroidAPI(), persistence: AppPersistenceStore = .shared) {
        self.api = api
        self.persistence = persistence
    }

    isolated deinit { operation?.cancel() }

    func restore() {
        cancel()
        phase = .restoring
        accountOperation = "keychain"
        let generation = persistence.boosteroidResetGeneration()
        operation = Task {
            do {
                let pending = await persistence.hasPendingBoosteroidSession()
                try Task.checkCancellation()
                requiresRecovery = pending
                guard let stored = try await persistence.loadBoosteroidCredential() else {
                    try Task.checkCancellation()
                    beginLogin()
                    return
                }
                try await restore(stored, generation: generation)
                try await loadLibrary()
            } catch { reportFailure(error) }
        }
    }

    func beginLogin() {
        cancel()
        let code = UUID()
        phase = .polling(code)
        accountOperation = "qr/sync"
        let generation = persistence.boosteroidResetGeneration()
        operation = Task {
            do {
                let deadline = ContinuousClock.now + .seconds(300)
                while deadline > .now {
                    try Task.checkCancellation()
                    if let approved = try await api.poll(code: code) {
                        try await accept(approved, previous: nil, generation: generation)
                        try await loadLibrary()
                        return
                    }
                    try await Task.sleep(for: .seconds(3))
                }
                throw BoosteroidError.expired
            } catch { reportFailure(error) }
        }
    }

    private func restore(_ stored: BoosteroidCredential, generation: UInt64) async throws {
        let cached = stored.pendingRenewal ?? stored.accessToken.map {
            BoosteroidTokens(accessToken: $0, refreshToken: stored.refreshToken, userData: stored.authorizationData)
        }
        if let cached {
            do {
                try await accept(cached, previous: stored, generation: generation)
                return
            } catch BoosteroidError.status(401, _) {}
        }
        try await renew(stored, generation: generation)
    }

    private func renew(_ stored: BoosteroidCredential, generation: UInt64) async throws {
        accountOperation = "refresh-token"
        let staged: BoosteroidCredential
        if let renewal, renewal.credential == stored, renewal.generation == generation {
            staged = try await renewal.task.value
        } else {
            let id = UUID()
            let task = Task { [api, persistence] in
                let renewed = try await api.renew(stored)
                let candidate = BoosteroidTokens(accessToken: renewed.accessToken, refreshToken: renewed.refreshToken ?? stored.pendingRenewal?.refreshToken ?? stored.refreshToken,
                                                 userData: renewed.userData ?? stored.pendingRenewal?.userData ?? stored.authorizationData)
                return try await persistence.stageBoosteroidRenewal(candidate, replacing: stored, resetGeneration: generation)
            }
            renewal = (id, stored, generation, task)
            defer {
                if renewal?.id == id {
                    renewal = nil
                }
            }
            staged = try await task.value
        }
        try Task.checkCancellation()
        guard let candidate = staged.pendingRenewal else { throw BoosteroidError.invalidResponse }
        try await accept(candidate, previous: staged, generation: generation)
    }

    private func renewedTokens(for accountID: String, rejected: BoosteroidTokens) async throws -> BoosteroidTokens {
        guard account?.id == accountID, let credential, let current = tokens else { throw BoosteroidError.wrongAccount }
        if current != rejected {
            return current
        }
        let generation = persistence.boosteroidResetGeneration()
        guard let saved = try await persistence.loadBoosteroidCredential(), saved.accountID == accountID else { throw BoosteroidError.expired }
        if saved == credential {
            try await renew(saved, generation: generation)
        } else {
            try await restore(saved, generation: generation)
        }
        guard account?.id == accountID, let tokens else { throw BoosteroidError.wrongAccount }
        return tokens
    }

    private func accept(_ candidate: BoosteroidTokens, previous: BoosteroidCredential?, generation: UInt64) async throws {
        accountOperation = "user"
        let identity = try await api.account(tokens: candidate)
        if var original = previous, original.accountID != identity.id {
            if original.pendingRenewal != nil {
                original.pendingRenewal = nil
                try await persistence.saveBoosteroidCredential(original, resetGeneration: generation, replacing: previous)
            }
            throw BoosteroidError.wrongAccount
        }
        guard let refresh = candidate.refreshToken, !refresh.isEmpty else { throw BoosteroidError.invalidResponse }
        let record = BoosteroidCredential(accountID: identity.id, refreshToken: refresh, authorizationData: candidate.userData, accessToken: candidate.accessToken)
        try Task.checkCancellation()
        accountOperation = "keychain"
        try await persistence.saveBoosteroidCredential(record, resetGeneration: generation, replacing: previous)
        try Task.checkCancellation()
        let pending = await persistence.boosteroidSession(accountID: identity.id)
        try Task.checkCancellation()
        requiresRecovery = pending != nil
        pendingGameID = pending?.appID
        accountDiagnostic = nil
        credential = record
        account = identity
        tokens = candidate
        phase = .library
    }

    func refreshLibrary() {
        guard !loading, phase == .library else { return }
        loading = true
        operation = Task {
            do { try await loadLibrary() } catch { reportFailure(error) }
        }
    }

    private func loadLibrary() async throws {
        guard let tokens else { return }
        loading = true
        hasError = false
        accountOperation = "installed"
        let result: [BoosteroidGame]
        do {
            result = try await api.library(tokens: tokens)
        } catch BoosteroidError.status(401, _) {
            guard let account else { throw BoosteroidError.expired }
            let renewed = try await renewedTokens(for: account.id, rejected: tokens)
            accountOperation = "installed"
            result = try await api.library(tokens: renewed)
        }
        try Task.checkCancellation()
        games = result
        loading = false
    }

    func refreshPendingSession() async {
        guard let account else { return }
        let pending = await persistence.boosteroidSession(accountID: account.id)
        guard self.account?.id == account.id else { return }
        requiresRecovery = pending != nil
        pendingGameID = pending?.appID
    }

    func makePlayer(gameID: Int, coordinator: CloudSessionCoordinator, mode: BoosteroidMode, recoveryOnly: Bool = false) -> BoosteroidPlayer? {
        guard let tokens, let account else { return nil }
        let renew: BoosteroidPlayer.RenewTokens = { [weak self, id = account.id] rejected in
            guard let self else { throw BoosteroidError.expired }
            return try await renewedTokens(for: id, rejected: rejected)
        }
        if let player = coordinator.recoveryOwner(for: .boosteroid, as: BoosteroidPlayer.self),
           player.ownsRecovery(accountID: account.id, gameID: gameID, coordinator: coordinator)
        {
            player.updateRecoveryTokens(tokens, renew: renew)
            return player
        }
        return BoosteroidPlayer(allocation: .init(api: api, tokens: tokens, accountID: account.id, gameID: gameID),
                                coordinator: coordinator, persistence: persistence, mode: mode, gameName: games.first { $0.id == gameID }?.name, recoveryOnly: recoveryOnly, renewTokens: renew)
    }

    func signOut() async -> Bool {
        if let account, await persistence.boosteroidSession(accountID: account.id) != nil {
            return false
        }
        cancel()
        let result = await persistence.clearPersistentData(for: .boosteroid)
        guard result.isComplete else {
            hasError = true
            return false
        }
        clearAccount()
        return true
    }

    func cancel() {
        operation?.cancel()
        operation = nil
        loading = false
        hasError = false
        accountDiagnostic = nil
        if case .polling = phase {
            phase = .signedOut
        }
    }

    func deactivateForInactiveProvider() async {
        cancel()
        clearAccount()
    }

    private func clearAccount() {
        pendingGameID = nil
        account = nil
        games = []
        tokens = nil
        credential = nil
        phase = .signedOut
    }

    private func reportFailure(_ error: Error) {
        guard !Task.isCancelled else { return }
        accountDiagnostic = BoosteroidError.diagnostic(accountOperation, error)
        switch error {
        case BoosteroidError.wrongAccount, BoosteroidError.expired, BoosteroidError.status(401, _):
            clearAccount()
        default: break
        }
        hasError = true
        loading = false
        if phase != .library {
            phase = .failed
        }
    }
}
