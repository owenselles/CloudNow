import Foundation

/// Only public Steam identifiers cross this boundary. Boosteroid IDs, account
/// state and the original store links stay in the library.
nonisolated enum BoosteroidSteamArt {
    static func appID(in game: [String: Any]) -> UInt32? {
        if let platforms = game["platform"], !(platforms is NSNull) {
            guard let ids = platforms as? [Int], ids.isEmpty || ids.first == 6 else { return nil }
        }
        guard let stores = game["stores"] as? [String: Any],
              stores.keys.filter({ $0.lowercased() == "steam" }).count == 1,
              let link = stores["steam"] as? String, link.utf8.count <= 2048,
              let parts = URLComponents(string: link), parts.scheme?.lowercased() == "https",
              parts.percentEncodedHost?.lowercased() == "store.steampowered.com",
              parts.user == nil, parts.password == nil, parts.port == nil else { return nil }
        var segments = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        if segments.last == "" {
            segments.removeLast()
        }
        guard (3 ... 4).contains(segments.count), segments[0].isEmpty, segments[1] == "app",
              segments[2].allSatisfy({ $0.isASCII && $0.isNumber }),
              let id = UInt32(segments[2]), id > 0 else { return nil }
        if segments.count == 4 {
            guard let slug = segments.last?.removingPercentEncoding, !slug.isEmpty,
                  slug != ".", slug != "..", !slug.contains("/"), !slug.contains("\\") else { return nil }
        }
        return id
    }

    struct Context: Hashable, Sendable {
        let language: String
        let country: String

        init(locale: String, region: String?) {
            let languages = [
                "de": "german", "fr": "french", "es": "spanish", "it": "italian", "ja": "japanese",
                "ko": "koreana", "pl": "polish", "ru": "russian", "uk": "ukrainian", "pt": "portuguese",
                "pt-BR": "brazilian", "zh": "schinese", "zh-Hant": "tchinese", "tr": "turkish",
                "sv": "swedish", "da": "danish", "fi": "finnish", "nb": "norwegian", "nl": "dutch",
                "cs": "czech", "hu": "hungarian", "ro": "romanian", "th": "thai", "vi": "vietnamese",
                "el": "greek", "id": "indonesian",
            ]
            let code = locale.split(separator: "-").first.map(String.init) ?? locale
            language = languages[locale] ?? languages[locale.hasPrefix("zh-Hant") ? "zh-Hant" : code] ?? "english"
            if let region, region.count == 2, region.allSatisfy({ $0.isASCII && $0.isLetter }) {
                country = region.uppercased()
            } else {
                country = "US"
            }
        }
    }

    static func request(ids: Set<UInt32>, context: Context) throws -> URLRequest {
        let input: [String: Any] = [
            "ids": ids.sorted().map { ["appid": $0] },
            "context": ["language": context.language, "country_code": context.country],
            "data_request": ["include_assets": true],
        ]
        let data = try JSONSerialization.data(withJSONObject: input, options: .sortedKeys)
        guard let json = String(data: data, encoding: .utf8) else { throw URLError(.badURL) }
        let endpoint = URL(string: "https://api.steampowered.com/IStoreBrowseService/GetItems/v1/")!
        let url = endpoint.appending(queryItems: [URLQueryItem(name: "input_json", value: json)])
        return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    }

    static func covers(in data: Data, requested: Set<UInt32>) throws -> [UInt32: URL] {
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        guard let response = json?["response"] as? [String: Any],
              let rows = response["store_items"] as? [[String: Any]] else { throw URLError(.cannotParseResponse) }
        var result: [UInt32: URL] = [:]
        var seen = Set<UInt32>()
        for row in rows {
            func number(_ key: String) -> UInt32? {
                guard let value = row[key] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
                return value as? UInt32
            }
            guard let id = number("id") ?? number("appid"), requested.contains(id) else { continue }
            guard seen.insert(id).inserted else { result[id] = nil; continue }
            guard number("success") == 1, row["item_type"] == nil || number("item_type") == 0,
                  row["id"] == nil || number("id") == id, row["appid"] == nil || number("appid") == id,
                  let assets = row["assets"] as? [String: Any],
                  let format = assets["asset_url_format"] as? String,
                  format.utf8.count <= 1024, format.components(separatedBy: "${FILENAME}").count == 2 else { continue }
            for field in ["library_capsule_2x", "library_capsule"] {
                guard let file = assets[field] as? String, !file.isEmpty, file.utf8.count <= 512 else { continue }
                let path = format.replacingOccurrences(of: "${FILENAME}", with: file)
                guard let url = URL(string: "https://shared.steamstatic.com/store_item_assets/" + path),
                      validatedID(url) == id else { continue }
                result[id] = url
                break
            }
        }
        return result
    }

    static func validatedID(_ url: URL) -> UInt32? {
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme == "https", parts.percentEncodedHost == "shared.steamstatic.com",
              parts.user == nil, parts.password == nil, parts.port == nil, parts.fragment == nil else { return nil }
        let path = parts.percentEncodedPath.split(separator: "/", omittingEmptySubsequences: false)
        guard path.count >= 6, path.prefix(4).elementsEqual(["", "store_item_assets", "steam", "apps"]),
              let id = UInt32(path[4]), id > 0, String(id) == path[4] else { return nil }
        for component in path.dropFirst(5) {
            guard !component.isEmpty, component != ".", component != "..",
                  component.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }) else { return nil }
        }
        return id
    }
}
