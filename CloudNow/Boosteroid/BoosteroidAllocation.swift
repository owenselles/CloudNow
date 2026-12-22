import Foundation

nonisolated struct BoosteroidAllocation: Sendable {
    let api: BoosteroidAPI
    var tokens: BoosteroidTokens
    let accountID: String
    let gameID: Int

    var probeGateway: (@Sendable (URL) async throws -> Void)?
    var measureGateway: @Sendable (URL) async throws -> Duration = BoosteroidSocket.probe

    private enum ProbeResult: Sendable {
        case reached(URL, Duration)
        case failed
        case deadline
    }

    static func usableIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value != "0" && value != "00000000-0000-0000-0000-000000000000" && !value.contains(where: { $0.isWhitespace || $0.isNewline })
    }

    struct Start: Decodable, Sendable {
        struct Gateway: Decodable, Sendable {
            let address: String
            let priority: Bool

            init(address: String, priority: Bool) {
                self.address = address
                self.priority = priority
            }

            private enum CodingKeys: String, CodingKey { case address, priority }

            init(from decoder: Decoder) throws {
                // A bad candidate must not discard the session ID returned alongside it.
                let fields = try? decoder.container(keyedBy: CodingKeys.self)
                address = (try? fields?.decode(String.self, forKey: .address)) ?? ""
                priority = (try? fields?.decode(Bool.self, forKey: .priority)) ?? false
            }
        }

        let sessionId: String
        let gateways: [Gateway]?
    }

    struct Details: Decodable, Sendable {
        let gw: String?
        let queryString: String?
        let userId: Int?
        let sessionId: String?

        func route(gateway: String, width: Int, height: Int) -> (probe: URL, native: URL)? {
            guard let queryString else { return nil }
            let query = queryString.hasPrefix("?") ? queryString.dropFirst() : queryString[...]
            var authority = gateway.hasPrefix("https://") ? String(gateway.dropFirst(8)) : gateway
            if authority.hasSuffix("/") {
                authority.removeLast()
            }
            let hasPort = authority.contains(":") && !authority.hasSuffix("]")
            guard !authority.isEmpty, !authority.contains(where: { "/@?#%\\".contains($0) || $0.isWhitespace }),
                  !authority.hasSuffix(":"), !query.isEmpty, query.utf8.count <= 32768,
                  !queryString.contains("#"), !queryString.contains(where: \.isWhitespace),
                  let origin = URLComponents(string: "https://" + authority), let host = origin.host, !host.isEmpty,
                  !hasPort || origin.port.map({ (1 ... 65535).contains($0) }) == true,
                  let probe = URL(string: "wss://\(authority)/?\(query)&ping=1", encodingInvalidCharacters: false),
                  let native = URL(string: "wss://\(authority)/native?\(query)&x=\(width)&y=\(height)&lang=\(Locale.current.language.languageCode?.identifier ?? "en")&tv=1&clientType=native&devType=tv&os=tvos", encodingInvalidCharacters: false)
            else { return nil }
            return (probe, native)
        }
    }

    private struct Envelope<T: Decodable>: Decodable { let data: T }
    struct LastSession: Decodable, Sendable {
        let sessionId: String?
        let appId: Int?
        let status: String?

        var live: Bool {
            status?.caseInsensitiveCompare("LI") == .orderedSame
        }

        var ended: Bool {
            status?.caseInsensitiveCompare("EN") == .orderedSame
        }
    }

    var queueURL: URL {
        var parts = URLComponents()
        parts.scheme = "wss"
        parts.host = BoosteroidAPI.origin.host
        parts.path = "/ws"
        parts.queryItems = [.init(name: "uid", value: accountID), .init(name: "token", value: tokens.accessToken)]
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return parts.url!
    }

    func enqueue() async throws {
        _ = try await api.request("api/v2/streaming/session/enqueue", method: "POST", body: JSONEncoder().encode(["appId": gameID]), tokens: tokens, success: [200, 204])
    }

    func dequeue() async throws {
        _ = try await api.request("api/v2/streaming/session/dequeue", method: "POST", tokens: tokens, success: [200, 204])
    }

    func finish(sessionID: String) async throws {
        guard Self.usableIdentifier(sessionID) else { throw BoosteroidError.invalidResponse }
        _ = try await api.request("api/v1/streaming/session/finish", method: "POST",
                                  body: JSONEncoder().encode(["sessionId": sessionID]), tokens: tokens, success: [200, 202, 204])
    }

    func eligibleForLegacyStart() async throws {
        struct Possibility: Decodable { let possibility: Int }
        let data = try await api.request("api/v1/streaming/user/possibility", query: [.init(name: "appId", value: String(gameID))], tokens: tokens)
        _ = try JSONDecoder().decode(Envelope<Possibility>.self, from: data)
        guard try await activeCount() == 0 else { throw BoosteroidError.invalidResponse }
    }

    func start(token: String?) async throws -> Start {
        let body: Data
        let version: String
        if let token {
            guard Self.usableIdentifier(token) else { throw BoosteroidError.invalidResponse }
            version = "v2"
            body = try JSONEncoder().encode(["sessionToken": token])
        } else {
            version = "v1"
            body = try JSONEncoder().encode(["id": gameID])
        }
        let data = try await api.request("api/\(version)/streaming/session/start", method: "POST", body: body, tokens: tokens, success: [200, 201])
        if token == nil {
            struct Legacy: Decodable { let url: String }
            let url = try JSONDecoder().decode(Envelope<Legacy>.self, from: data).data.url
            let items = URLComponents(string: url)?.queryItems ?? []
            guard items.count == 1, let id = items.first?.value, Self.usableIdentifier(id) else { throw BoosteroidError.invalidResponse }
            return Start(sessionId: id, gateways: nil)
        }
        let start = try JSONDecoder().decode(Envelope<Start>.self, from: data).data
        guard Self.usableIdentifier(start.sessionId) else { throw BoosteroidError.invalidResponse }
        return start
    }

    func controlURL(for start: Start, width: Int, height: Int) async throws -> URL {
        guard Self.usableIdentifier(start.sessionId) else { throw BoosteroidError.invalidResponse }
        let data = try await api.request("api/v1/streaming/session/details", method: "POST", query: [.init(name: "session", value: start.sessionId)], tokens: tokens)
        let details = try JSONDecoder().decode(Envelope<Details?>.self, from: data).data
        guard let details else { throw BoosteroidError.detailsPending }
        guard details.sessionId == nil || details.sessionId == start.sessionId,
              details.userId == nil || details.userId.map(String.init) == accountID else { throw BoosteroidError.wrongAccount }
        guard let query = details.queryString, !query.isEmpty else { throw BoosteroidError.detailsPending }
        let deadline = ContinuousClock.now + .seconds(15)
        var tried = Set<URL>()
        func reachable(_ candidates: [Start.Gateway]) async throws -> URL? {
            for preferred in [true, false] {
                let routes = candidates.compactMap { candidate -> (probe: URL, native: URL)? in
                    guard candidate.priority == preferred,
                          let route = details.route(gateway: candidate.address, width: width, height: height),
                          tried.insert(route.probe).inserted else { return nil }
                    return route
                }
                for offset in stride(from: 0, to: routes.count, by: 8) {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else { throw URLError(.timedOut) }
                    // Rank replies by post-open ping, giving slower TLS handshakes a
                    // bounded chance to beat the first reachable route in this tier.
                    let best = await withTaskGroup(of: ProbeResult.self, returning: URL?.self) { group in
                        for route in routes.dropFirst(offset).prefix(8) {
                            group.addTask {
                                do {
                                    if let probeGateway {
                                        try await probeGateway(route.probe)
                                        return .reached(route.native, .zero)
                                    }
                                    let delay = try await measureGateway(route.probe)
                                    return .reached(route.native, delay)
                                } catch { return .failed }
                            }
                        }
                        var winner: (URL, Duration)?
                        var remaining = min(8, routes.count - offset)
                        for await result in group {
                            remaining -= 1
                            if case .deadline = result {
                                break
                            }
                            if case let .reached(url, delay) = result {
                                if winner == nil, remaining > 0 {
                                    group.addTask {
                                        try? await Task.sleep(for: .milliseconds(150))
                                        return .deadline
                                    }
                                }
                                if winner.map({ delay < $0.1 }) ?? true {
                                    winner = (url, delay)
                                }
                            }
                            if remaining == 0 {
                                break
                            }
                        }
                        group.cancelAll()
                        return winner?.0
                    }
                    try Task.checkCancellation()
                    if let best {
                        return best
                    }
                }
            }
            return nil
        }
        if let assigned = details.gw, let url = try await reachable([.init(address: assigned, priority: true)]) {
            return url
        }
        if let url = try await reachable(start.gateways ?? []) {
            return url
        }
        let directory = try await api.request("api/v1/streaming/gateways", tokens: tokens)
        let candidates = try JSONDecoder().decode(Envelope<[Start.Gateway]>.self, from: directory).data
        guard let url = try await reachable(candidates) else { throw BoosteroidError.invalidResponse }
        return url
    }

    func activeCount() async throws -> Int {
        struct Active: Decodable { let active_sessions: Int }
        let data = try await api.request("api/v1/streaming/user/active-sessions", tokens: tokens)
        return try JSONDecoder().decode(Envelope<Active>.self, from: data).data.active_sessions
    }

    func lastSession() async throws -> LastSession? {
        do {
            let data = try await api.request("api/v1/streaming/user/last-session", tokens: tokens)
            return try JSONDecoder().decode(Envelope<LastSession?>.self, from: data).data
        } catch BoosteroidError.status(404, _) { return nil }
    }

    /// Some clients have a live-history route. If it is unavailable, corroborate with
    /// the documented history and count endpoints for this account.
    func hasNoLiveSession() async throws -> Bool {
        do {
            let data = try await api.request("api/v1/streaming/user/last-session/live", tokens: tokens)
            let envelope = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            guard envelope?["data"] is NSNull else { return false }
        } catch BoosteroidError.status(404, _) {
            let last = try await lastSession()
            guard last == nil || last?.ended == true else { return false }
        }
        return try await activeCount() == 0
    }

    func detailsAreGone(sessionID: String) async throws -> Bool {
        guard Self.usableIdentifier(sessionID) else { return false }
        do {
            _ = try await api.request("api/v1/streaming/session/details", method: "POST", query: [.init(name: "session", value: sessionID)], tokens: tokens)
            return false
        } catch let BoosteroidError.status(status, _) where status == 404 || status == 410 { return true }
    }

    func confirmedEnd(sessionID: String) async throws -> Bool {
        guard Self.usableIdentifier(sessionID), let last = try await lastSession() else { return false }
        guard last.sessionId == sessionID, last.appId == gameID, last.ended else { return false }
        return try await activeCount() == 0
    }
}

nonisolated enum BoosteroidQueueEvent: Equatable {
    case waiting(position: Int?)
    case admitted(String)
    case removed
    case unrelated

    init(data: Data, gameID: Int) throws {
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard (object?["type"] as? String)?.lowercased() == "queues" else { self = .unrelated; return }
        let value: [String: Any]? = if let json = object?["value"] as? String, json.utf8.count <= 64 * 1024 {
            (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any]
        } else {
            object?["value"] as? [String: Any]
        }
        let app = value?["appId"] as? Int
        guard app == gameID else { self = .unrelated; return }
        switch (object?["action"] as? String)?.lowercased() {
        case "added", "state": self = .waiting(position: value?["position"] as? Int)
        case "start":
            guard let token = value?["token"] as? String, BoosteroidAllocation.usableIdentifier(token) else {
                self = .unrelated
                return
            }
            self = .admitted(token)
        case "removed", "canceled", "unavailable": self = .removed
        default: self = .unrelated
        }
    }
}

/// Both children finish before returning so a timed-out mutation cannot race the next End.
nonisolated func withBoosteroidTimeout<T: Sendable>(_ duration: Duration, operation: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await operation() }
        group.addTask {
            try await Task.sleep(for: duration)
            throw URLError(.timedOut)
        }
        defer { group.cancelAll() }
        guard let result = try await group.next() else { throw CancellationError() }
        return result
    }
}

nonisolated protocol BoosteroidControlSocket: Sendable {
    func open() async throws
    func send(_ text: String) async throws
    func receive() async throws -> Data
    func close()
}

final nonisolated class BoosteroidSocket: BoosteroidControlSocket {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(url: URL) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 15
        session = URLSession(configuration: configuration, delegate: BoosteroidRedirectPolicy(), delegateQueue: nil)
        task = session.webSocketTask(with: url)
        task.maximumMessageSize = 64 * 1024
    }

    static func probe(_ url: URL) async throws -> Duration {
        try await probe(socket: BoosteroidSocket(url: url))
    }

    @discardableResult static func probe(socket: any BoosteroidControlSocket) async throws -> Duration {
        let timeout = Task {
            try await Task.sleep(for: .seconds(3))
            socket.close()
        }
        defer { timeout.cancel(); socket.close() }
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await socket.open()
            let start = ContinuousClock.now
            let timestamp = Int64(Date().timeIntervalSince1970 * 1000)
            try await socket.send(#"{"type":"settings","action":"ping","value":\#(timestamp)}"#)
            _ = try await socket.receive()
            return ContinuousClock.now - start
        } onCancel: { socket.close() }
    }

    func open() async throws {
        task.resume()
        try await withBoosteroidTimeout(.seconds(5)) { [task] in
            try await Self.waitForPong { task.sendPing(pongReceiveHandler: $0) }
        }
    }

    static func waitForPong(_ send: (@escaping @Sendable (Error?) -> Void) -> Void) async throws {
        // A pong and a later socket-close error can reach the same Foundation handler.
        // Finishing a stream is thread-safe and only its first terminal result is delivered.
        let (stream, completion) = AsyncThrowingStream<Void, Error>.makeStream()
        send { completion.finish(throwing: $0) }
        var replies = stream.makeAsyncIterator()
        _ = try await replies.next()
        try Task.checkCancellation()
    }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func receive() async throws -> Data {
        switch try await task.receive() {
        case let .data(data): data
        case let .string(text): Data(text.utf8)
        @unknown default: throw BoosteroidError.invalidResponse
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }

    deinit { session.invalidateAndCancel() }
}
