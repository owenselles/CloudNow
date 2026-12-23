#if DEBUG
    import Foundation
    import Security
    import Synchronization
    import UIKit

    enum BoosteroidUITestFixture {
        private static let persistence = AppPersistenceStore(
            preferences: UserDefaultsPreferencesStore(defaults: UserDefaults(suiteName: "CloudNow.BoosteroidFixture.\(UUID())")!),
            cacheDirectory: nil,
            boosteroidCredentialStore: credentials()
        )

        private static func credentials() -> any SecureCredentialStore {
            guard let scope = ProcessInfo.processInfo.environment["CLOUDNOW_FIXTURE_KEYCHAIN"], let id = UUID(uuidString: scope) else {
                return FixtureCredentialStore()
            }
            return KeychainCredentialStore(namespace: .boosteroid, service: "CloudNow.BoosteroidFixture." + id.uuidString)
        }

        static func makeModel() -> BoosteroidAccountModel {
            BoosteroidAccountModel(api: .init(transport: FixtureTransport()), persistence: persistence)
        }

        private static func cacheWideArtwork() async -> URL {
            let url = URL(string: "https://artwork.invalid/racing-banner")!
            let image = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 120)).image { renderer in
                for (index, color) in [UIColor.systemIndigo, .systemPurple, .systemTeal, .systemBlue].enumerated() {
                    color.setFill()
                    renderer.fill(CGRect(x: index * 80, y: 0, width: 80, height: 120))
                }
            }
            for size in [ArtworkImagePipeline.boxArtPixelSize, ArtworkImagePipeline.heroArtPixelSize] {
                await ArtworkImagePipeline.shared.cacheFixtureArtwork(image.cgImage!, for: url, maxPixelSize: size)
            }
            return url
        }

        private final nonisolated class FixtureCredentialStore: SecureCredentialStore {
            private let record = Mutex<Data?>(nil)
            func load() throws -> Data {
                guard let data = record.withLock({ $0 }) else { throw KeychainService.KeychainError.loadFailed(errSecItemNotFound) }
                return data
            }

            func save(_ data: Data) throws {
                record.withLock { $0 = data }
            }

            func delete() throws {
                record.withLock { $0 = nil }
            }
        }

        nonisolated struct SteamArtwork: HTTPTransport {
            func data(for request: URLRequest) async throws -> (Data, URLResponse) {
                guard let url = request.url else { throw URLError(.badURL) }
                let data: Data
                switch url.host {
                case "api.steampowered.com":
                    let json = #"{"response":{"store_items":[{"id":620,"success":1,"assets":{"asset_url_format":"steam/apps/620/${FILENAME}?t=1","library_capsule_2x":"fixture/portrait.jpg"}}]}}"#
                    data = Data(json.utf8)
                case "shared.steamstatic.com":
                    data = await MainActor.run {
                        UIGraphicsImageRenderer(size: CGSize(width: 200, height: 300)).jpegData(withCompressionQuality: 0.9) { context in
                            UIColor.systemTeal.setFill()
                            context.fill(CGRect(x: 0, y: 0, width: 200, height: 300))
                            UIColor.systemYellow.setFill()
                            context.cgContext.fillEllipse(in: CGRect(x: 50, y: 80, width: 100, height: 100))
                        }
                    }
                default: throw URLError(.badURL)
                }
                return (data, HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }

        private actor FixtureTransport: HTTPTransport {
            private var pendingChallenge: String?
            private var recoveryChecks = 0
            private var seededRecovery = false

            func data(for request: URLRequest) async throws -> (Data, URLResponse) {
                guard let url = request.url else { throw BoosteroidError.invalidResponse }
                let json: String
                switch url.path {
                case "/api/v1/auth/login/qr-code/sync", "/api/v1/auth/refresh-token":
                    if ProcessInfo.processInfo.arguments.contains("--cloudnow-ui-boosteroid-saved-login") {
                        return (Data(), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
                    }
                    if url.path.hasSuffix("/sync") {
                        let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
                        guard let code = body?["auth-code"] as? String else { throw BoosteroidError.invalidResponse }
                        if pendingChallenge != code {
                            pendingChallenge = code
                            return (Data(), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
                        }
                    }
                    json = #"{"data":{"access_token":"fixture-access","refresh_token":"fixture-refresh"}}"#
                case "/api/v1/user":
                    guard request.value(forHTTPHeaderField: "Authorization") == "fixture-access" else { throw BoosteroidError.expired }
                    if !seededRecovery, ProcessInfo.processInfo.arguments.contains("--cloudnow-ui-boosteroid-recovery") {
                        seededRecovery = true
                        let rejoining = ProcessInfo.processInfo.arguments.contains("--cloudnow-ui-boosteroid-slow-rejoin")
                        await persistence.saveBoosteroidSession(.init(appID: 501, sessionID: rejoining ? "owned" : nil, awaitingStart: !rejoining, startSubmittedAt: Date(timeIntervalSinceNow: -120)), accountID: "20609")
                    }
                    json = #"{"data":{"id":20609,"name":"Boosteroid Fixture Player"}}"#
                case "/api/v1/streaming/user/last-session":
                    if ProcessInfo.processInfo.arguments.contains("--cloudnow-ui-boosteroid-slow-rejoin") {
                        try await Task.sleep(for: .seconds(15))
                        json = #"{"data":{"appId":501,"sessionId":"owned","status":"LI"}}"#
                        break
                    }
                    if ProcessInfo.processInfo.arguments.contains("--cloudnow-ui-boosteroid-discovered-game") {
                        json = #"{"data":{"appId":501,"sessionId":"other-device","status":"LI"}}"#
                        break
                    }
                    return (Data(), HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!)
                case "/api/v1/streaming/user/last-session/live":
                    if ProcessInfo.processInfo.arguments.contains("--cloudnow-ui-boosteroid-slow-cleanup") {
                        if recoveryChecks == 0 {
                            try await Task.sleep(for: .seconds(7))
                        }
                        recoveryChecks += 1
                        json = #"{"data":null}"#
                        break
                    }
                    recoveryChecks += 1
                    json = recoveryChecks == 1 ? #"{"data":{}}"# : #"{"data":null}"#
                case "/api/v1/streaming/user/active-sessions":
                    json = #"{"data":{"active_sessions":0}}"#
                case "/api/v1/boostore/applications/installed":
                    if ProcessInfo.processInfo.arguments.contains("--cloudnow-ui-boosteroid-saved-login") {
                        try await credentials().delete()
                    }
                    let banner = await cacheWideArtwork()
                    json = """
                    {"data":[{"id":501,"name":"Fixture Racing","publisher":"Fixture Studio","bannerImage":"\(banner.absoluteString)"},
                             {"id":502,"name":"Fixture Adventure","underEula":true,"platform":[6],"stores":{"steam":"https://store.steampowered.com/app/620"}},
                             {"id":503,"name":"Fixture Strategy","controller":false}],
                     "meta":{"current_page":1,"last_page":1}}
                    """
                default: throw BoosteroidError.invalidResponse
                }
                return (Data(json.utf8), HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        }
    }
#endif
