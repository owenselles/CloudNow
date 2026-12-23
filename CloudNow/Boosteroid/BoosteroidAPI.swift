import Foundation
import os.log

private nonisolated let qrLog = Logger(subsystem: "com.owenselles.CloudNow2", category: "BoosteroidQR")

nonisolated struct BoosteroidCredential: Codable, Equatable, Sendable {
    let accountID: String
    let refreshToken: String
    let authorizationData: String?
    var accessToken: String?
    var pendingRenewal: BoosteroidTokens?
}

nonisolated struct BoosteroidTokens: Codable, Equatable, Sendable {
    let accessToken: String
    let refreshToken: String?
    let userData: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case userData = "user_data"
    }
}

nonisolated struct BoosteroidAccount: Sendable {
    let id: String
    let name: String
}

nonisolated struct BoosteroidGame: Identifiable, Hashable, Sendable {
    let id: Int
    let name: String
    let posterURL: URL?
    let heroURL: URL?
    let publisher: String?
    let installToPlay: Bool
    let steamArtworkID: UInt32?
    let inMaintenance: Bool
    let supportsController: Bool?

    init?(object: [String: Any]) {
        guard let id = (object["id"] ?? object["appId"] ?? object["applicationId"]) as? Int,
              id > 0,
              let name = (object["name"] ?? object["title"]) as? String,
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        self.id = id
        self.name = String(name.prefix(512))
        let icon = Self.imageURL(object["icon"])
        let cover = Self.imageURL(object["cover"])
        let banner = Self.imageURL(object["bannerImage"])
        posterURL = icon ?? cover ?? banner
        heroURL = banner ?? cover ?? icon
        publisher = (object["publisher"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(512)) }
        installToPlay = object["underEula"] as? Bool == true
        steamArtworkID = installToPlay ? BoosteroidSteamArt.appID(in: object) : nil
        inMaintenance = object["maintenance"] as? Bool == true
        supportsController = object["controller"] as? Bool
    }

    private static func imageURL(_ value: Any?) -> URL? {
        guard let string = value as? String, let url = URL(string: string),
              url.scheme == "https", let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }
}

nonisolated enum BoosteroidError: Error, Equatable {
    case invalidResponse
    case unsupportedVideoPacketSize(Int)
    case status(Int, code: Int?)
    case detailsPending
    case wrongAccount
    case expired

    static func diagnostic(_ operation: String, _ error: Error) -> String {
        switch error {
        case let BoosteroidError.status(status, code):
            [operation, "HTTP \(status)", code.map(String.init)].compactMap { $0 }.joined(separator: " · ")
        case let KeychainService.KeychainError.loadFailed(status), let KeychainService.KeychainError.saveFailed(status), let KeychainService.KeychainError.deleteFailed(status):
            "\(operation) · OSStatus \(status)"
        case let error as URLError: "\(operation) · URL \(error.errorCode)"
        case let BoosteroidError.unsupportedVideoPacketSize(size): "\(operation) · MTU \(size)"
        case is DecodingError, BoosteroidError.invalidResponse: "\(operation) · response"
        case BoosteroidError.wrongAccount: "\(operation) · identity"
        case BoosteroidError.detailsPending: "\(operation) · pending"
        default: operation
        }
    }
}

final nonisolated class BoosteroidRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_: URLSession, task _: URLSessionTask,
                    willPerformHTTPRedirection _: HTTPURLResponse, newRequest _: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void)
    {
        completionHandler(nil)
    }
}

nonisolated struct BoosteroidAPI: Sendable {
    private static let tvClientID = 6
    static let origin = URL(string: "https://cloud.boosteroid.com")!
    let transport: any HTTPTransport

    init(transport: any HTTPTransport) {
        self.transport = transport
    }

    init() {
        transport = Self.productionTransport
    }

    private static let productionTransport: any HTTPTransport = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        return URLSessionHTTPTransport(session: URLSession(configuration: configuration, delegate: BoosteroidRedirectPolicy(), delegateQueue: nil))
    }()

    static func validationURL(code: UUID) -> URL {
        origin.appending(path: "api/v1/auth/login/qr-code/validate").appending(queryItems: [
            URLQueryItem(name: "auth-code", value: code.uuidString.lowercased()),
        ])
    }

    func poll(code: UUID) async throws -> BoosteroidTokens? {
        let body = try JSONSerialization.data(withJSONObject: ["auth-code": code.uuidString.lowercased(), "clientId": Self.tvClientID])
        do {
            let (data, http) = try await response("api/v1/auth/login/qr-code/sync", method: "POST", query: [], body: body, tokens: nil)
            try Task.checkCancellation()
            // TV sync grants approval only on HTTP 200 with renewable credentials.
            guard http.statusCode == 200 else {
                qrLog.debug("Waiting for QR approval (HTTP \(http.statusCode, privacy: .public))")
                return nil
            }
            guard let tokens = try? decodeTokens(data), let refresh = tokens.refreshToken, !refresh.isEmpty else {
                qrLog.debug("Waiting for QR approval (HTTP 200 without complete credentials)")
                return nil
            }
            return tokens
        } catch let error as URLError where error.code != .cancelled {
            try Task.checkCancellation()
            qrLog.debug("QR sync transport error \(error.errorCode, privacy: .public)")
            return nil
        }
    }

    func renew(_ credential: BoosteroidCredential) async throws -> BoosteroidTokens {
        let body = try JSONSerialization.data(withJSONObject: ["refresh_token": credential.pendingRenewal?.refreshToken ?? credential.refreshToken, "client_id": Self.tvClientID])
        return try await decodeTokens(request("api/v1/auth/refresh-token", method: "POST", body: body))
    }

    private func decodeTokens(_ data: Data) throws -> BoosteroidTokens {
        struct Envelope: Decodable { let data: BoosteroidTokens }
        let decoder = JSONDecoder()
        let tokens = try (try? decoder.decode(Envelope.self, from: data).data) ?? decoder.decode(BoosteroidTokens.self, from: data)
        guard !tokens.accessToken.isEmpty, tokens.accessToken.utf8.count <= 16384, tokens.refreshToken?.utf8.count ?? 0 <= 16384, tokens.refreshToken?.isEmpty != true,
              tokens.userData?.utf8.count ?? 0 <= 32768,
              [tokens.accessToken, tokens.userData].compactMap({ $0 }).allSatisfy({ $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { throw BoosteroidError.invalidResponse }
        return tokens
    }

    func account(tokens: BoosteroidTokens) async throws -> BoosteroidAccount {
        let data = try await request("api/v1/user", tokens: tokens)
        let root = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        let user = root?["data"] as? [String: Any] ?? root
        let identifier = user?["id"] ?? user?["user_id"] ?? user?["userId"]
        let id = (identifier as? Int).map(String.init) ?? identifier as? String
        guard let id, !id.isEmpty, id.utf8.count <= 256 else { throw BoosteroidError.invalidResponse }
        let name = user?["name"] ?? user?["nickname"] ?? user?["username"]
        return .init(id: id, name: String((name as? String ?? id).prefix(256)))
    }

    func library(tokens: BoosteroidTokens) async throws -> [BoosteroidGame] {
        var games: [BoosteroidGame] = []
        var ids = Set<Int>()
        for page in 1 ... 256 {
            let data = try await request("api/v1/boostore/applications/installed", query: [.init(name: "page", value: String(page))], tokens: tokens)
            let root = try JSONSerialization.jsonObject(with: data)
            let envelope = root as? [String: Any]
            guard let rows = (envelope?["data"] ?? envelope?["applications"] ?? root) as? [Any] else {
                throw BoosteroidError.invalidResponse
            }
            let parsed = rows.compactMap { ($0 as? [String: Any]).flatMap(BoosteroidGame.init) }
            guard rows.isEmpty || !parsed.isEmpty else { throw BoosteroidError.invalidResponse }
            games.append(contentsOf: parsed.filter { ids.insert($0.id).inserted })
            guard games.count <= 20000 else { throw BoosteroidError.invalidResponse }
            guard let meta = envelope?["meta"] else { return games }
            guard let meta = meta as? [String: Any], meta["current_page"] as? Int == page,
                  let last = meta["last_page"] as? Int, last >= page else { throw BoosteroidError.invalidResponse }
            if last == page {
                return games
            }
        }
        throw BoosteroidError.invalidResponse
    }

    func request(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: Data? = nil, tokens: BoosteroidTokens? = nil, success: Set<Int> = [200]) async throws -> Data {
        let (data, http) = try await response(path, method: method, query: query, body: body, tokens: tokens)
        guard success.contains(http.statusCode) else {
            let error = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            throw BoosteroidError.status(http.statusCode, code: error?["error_code"] as? Int ?? error?["code"] as? Int)
        }
        return data
    }

    private func response(_ path: String, method: String, query: [URLQueryItem], body: Data?, tokens: BoosteroidTokens?) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        var url = Self.origin.appending(path: path)
        if !query.isEmpty {
            url = url.appending(queryItems: query)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("CloudNow/tvOS", forHTTPHeaderField: "User-Agent")
        request.setValue("Apple TV", forHTTPHeaderField: "Device-Name")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("boosteroid_entrypoint_source=1;boosteroid_entrypoint_page=1", forHTTPHeaderField: "Cookie")
        request.setValue(tokens?.accessToken, forHTTPHeaderField: "Authorization")
        request.setValue(tokens?.userData, forHTTPHeaderField: "Authorization-Data")
        let (data, response) = try await transport.data(for: request, maximumResponseSize: 2 * 1024 * 1024)
        guard let http = response as? HTTPURLResponse else { throw BoosteroidError.invalidResponse }
        return (data, http)
    }
}
