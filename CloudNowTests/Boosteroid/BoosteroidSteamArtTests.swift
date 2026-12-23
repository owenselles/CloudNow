@testable import CloudNow
import Foundation
import Synchronization
import Testing

struct BoosteroidSteamArtTests {
    private static let context = BoosteroidSteamArt.Context(locale: "de-DE", region: "DE")
    private static let first = BoosteroidSteamCovers.Key(id: 620, context: context)
    private static let second = BoosteroidSteamCovers.Key(id: 42, context: context)
    private static let json = #"""
    {"response":{"store_items":[
    {"id":42,"success":1,"assets":{"asset_url_format":"steam/apps/42/${FILENAME}?t=20","library_capsule_2x":"../other.jpg","library_capsule":"small.jpg"}},
    {"appid":620,"id":620,"success":1,"assets":{"asset_url_format":"steam/apps/620/${FILENAME}?t=10","library_capsule":"small.jpg","library_capsule_2x":"abc123/large.jpg"}},
    {"id":11,"success":2,"assets":{"asset_url_format":"steam/apps/11/${FILENAME}","library_capsule":"bad.jpg"}},
    {"id":12,"success":1,"assets":{"asset_url_format":"steam/apps/620/${FILENAME}","library_capsule":"wrong.jpg"}},
    {"id":13,"success":1,"assets":{"asset_url_format":"steam/apps/13/${FILENAME}","library_capsule":"%2e%2e/bad.jpg"}},
    {"id":14,"success":1,"assets":{"asset_url_format":"steam/apps/14/${FILENAME}","library_capsule":"first.jpg"}},
    {"id":14,"success":1,"assets":{"asset_url_format":"steam/apps/14/${FILENAME}","library_capsule":"second.jpg"}}
    ]}}
    """#

    @Test func explicitSteamLinksKeepBoosteroidIdentityAndOrdinaryPosters() throws {
        var row: [String: Any] = ["id": 73, "name": "Fixture", "platform": [6], "underEula": true,
                                  "icon": "https://art.invalid/73", "stores": ["steam": "https://store.steampowered.com/app/620/Portal_2/?tag=private#details"]]
        let install = try #require(BoosteroidGame(object: row))
        #expect(install.steamArtworkID == 620 && install.id == 73)
        row["platform"] = [5, 6]
        #expect(BoosteroidGame(object: row)?.steamArtworkID == nil)
        row["platform"] = [6]
        row["underEula"] = false
        let ordinary = try #require(BoosteroidGame(object: row))
        #expect(ordinary.steamArtworkID == nil)
        #expect(ordinary.posterURL?.absoluteString == "https://art.invalid/73")
        row["underEula"] = true
        row["stores"] = ["steam": "https://store.steampowered.com/app/620", "Steam": "https://store.steampowered.com/app/42"]
        #expect(BoosteroidGame(object: row)?.steamArtworkID == nil)
    }

    @Test(arguments: [
        "http://store.steampowered.com/app/1", "https://store.steampowered.com.invalid/app/1",
        "https://user@store.steampowered.com/app/1", "https://store.steampowered.com:8443/app/1",
        "https://store.steampowered.com/bundle/1", "https://store.steampowered.com/sub/1",
        "https://store.steampowered.com/app/0", "https://store.steampowered.com/app/+2",
        "https://store.steampowered.com/app/4294967296", "https://store.steampowered.com/app/1/app/2",
        "https://store.steampowered.com/app/12%2F3", "https://store.steampowered.com/app/1/%2e%2e",
    ])
    func malformedAndAmbiguousLinksAreIgnored(_ link: String) {
        #expect(BoosteroidSteamArt.appID(in: ["stores": ["steam": link]]) == nil)
    }

    @Test func capsulesAreMatchedByRequestedIDAndRetainTheVersionAndHash() throws {
        let data = Data(Self.json.utf8)
        let covers = try BoosteroidSteamArt.covers(in: data, requested: [42, 620, 11, 12, 13, 14])
        #expect(covers.count == 2)
        #expect(covers[620]?.absoluteString == "https://shared.steamstatic.com/store_item_assets/steam/apps/620/abc123/large.jpg?t=10")
        #expect(covers[42]?.absoluteString == "https://shared.steamstatic.com/store_item_assets/steam/apps/42/small.jpg?t=20")
        #expect(try BoosteroidSteamArt.covers(in: data, requested: [11]).isEmpty)
    }

    @Test func visibleCardsShareOnePublicLookupAndRefreshAfterExpiry() async throws {
        let clock = Mutex(Date())
        let transport = RecordingHTTPTransport { _, _ in
            .init(json: Self.json, headers: ["Cache-Control": "public, max-age=120", "Age": "20"])
        }
        let covers = BoosteroidSteamCovers(metadata: transport, now: { clock.withLock { $0 } })
        async let first = covers.cover(for: Self.first)
        async let duplicate = covers.cover(for: Self.first)
        async let second = covers.cover(for: Self.second)
        let results = await (first, duplicate, second)
        #expect(results.0 == results.1 && results.0 != nil && results.2 != nil)
        let requests = await transport.requests()
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        let url = try #require(request.url)
        #expect(url.host == "api.steampowered.com")
        #expect(url.path(percentEncoded: true) == "/IStoreBrowseService/GetItems/v1/")
        #expect(request.allHTTPHeaderFields?.isEmpty != false)
        let query = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(query.map(\.name) == ["input_json"])
        let body = try #require(query.first?.value)
        let json = try #require(JSONSerialization.jsonObject(with: Data(body.utf8)) as? [String: Any])
        #expect(json["ids"] as? [[String: Int]] == [["appid": 42], ["appid": 620]])
        #expect(json["context"] as? [String: String] == ["country_code": "DE", "language": "german"])
        #expect(json["data_request"] as? [String: Bool] == ["include_assets": true])
        clock.withLock { $0.addTimeInterval(99) }
        #expect(await covers.cover(for: Self.first) == results.0)
        #expect(await transport.requests().count == 1)
        clock.withLock { $0.addTimeInterval(2) }
        _ = await covers.cover(for: Self.first)
        _ = await covers.cover(for: .init(id: 620, context: .init(locale: "en", region: "GB")))
        #expect(await transport.requests().count == 3)
        await covers.clear()
        _ = await covers.cover(for: Self.first)
        #expect(await transport.requests().count == 4)
    }

    @Test func transientAndMissingResultsBackOffWithoutPolling() async {
        let clock = Mutex(Date())
        let transport = RecordingHTTPTransport { _, index in
            index == 0 ? .init(statusCode: 429, headers: ["Retry-After": "45"]) : .init(json: Self.json)
        }
        let covers = BoosteroidSteamCovers(metadata: transport, now: { clock.withLock { $0 } })
        #expect(await covers.cover(for: Self.first) == nil)
        clock.withLock { $0.addTimeInterval(44) }
        #expect(await covers.cover(for: Self.second) == nil)
        #expect(await transport.requests().count == 1)
        clock.withLock { $0.addTimeInterval(1) }
        let missing = BoosteroidSteamCovers.Key(id: 11, context: Self.context)
        #expect(await covers.cover(for: missing) == nil)
        #expect(await covers.cover(for: missing) == nil)
        #expect(await transport.requests().count == 2)
        clock.withLock { $0.addTimeInterval(31) }
        #expect(await covers.cover(for: missing) == nil)
        #expect(await transport.requests().count == 3)
    }

    @Test func cancellationAndClearingNeverRestoreAStaleLookup() async {
        let (started, signal) = AsyncStream<Void>.makeStream()
        let transport = RecordingHTTPTransport { _, index in
            if index < 2 {
                signal.yield()
                try await Task.sleep(for: .seconds(5))
            }
            return .init(json: Self.json)
        }
        let covers = BoosteroidSteamCovers(metadata: transport)
        var events = started.makeAsyncIterator()
        let departing = Task { await covers.cover(for: Self.first) }
        _ = await events.next()
        departing.cancel()
        #expect(await departing.value == nil)
        let cleared = Task { await covers.cover(for: Self.first) }
        _ = await events.next()
        await covers.clear()
        #expect(await cleared.value == nil)
        #expect(await covers.cover(for: Self.first) != nil)
        #expect(await transport.requests().count == 3)
    }

    @Test func publicImagesUseOnlyTheDedicatedCache() async throws {
        let cache = URLCache(memoryCapacity: 1024 * 1024, diskCapacity: 0)
        let configuration = BoosteroidSteamCovers.configuration(cache: cache)
        #expect(configuration.httpCookieStorage == nil && !configuration.httpShouldSetCookies)
        #expect(configuration.urlCredentialStorage == nil)
        #expect(configuration.urlCache === cache)
        #expect(BoosteroidSteamCovers.configuration(cache: nil).urlCache == nil)
        let transport = RecordingHTTPTransport { _, _ in .init(data: Data([1])) }
        let covers = BoosteroidSteamCovers(images: transport, cache: cache)
        let url = try #require(URL(string: "https://shared.steamstatic.com/store_item_assets/steam/apps/620/art.jpg?t=9"))
        let (data, response) = try await covers.imageData(for: url)
        let request = try #require(await transport.requests().first)
        #expect(request.url == url && request.cachePolicy == .useProtocolCachePolicy)
        cache.storeCachedResponse(.init(response: response, data: data), for: request)
        #expect(cache.cachedResponse(for: request) != nil)
        await covers.clear()
        #expect(cache.cachedResponse(for: request) == nil)
        let other = try #require(URL(string: "https://art.invalid/store_item_assets/steam/apps/620/art.jpg"))
        await #expect(throws: URLError(.resourceUnavailable)) { try await covers.imageData(for: other) }
        #expect(await transport.requests().count == 1)
    }
}
