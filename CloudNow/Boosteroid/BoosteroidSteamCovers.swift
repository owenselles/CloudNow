import Foundation

/// A short collection window batches visible cards. One request at a time
/// also lets a rate limit stop the next batch before it leaves the device.
actor BoosteroidSteamCovers {
    static let shared: BoosteroidSteamCovers = {
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("--cloudnow-ui-testing") || ProcessInfo.processInfo.environment["CLOUDNOW_UI_TESTING"] == "1" {
                let fixture = BoosteroidUITestFixture.SteamArtwork()
                return BoosteroidSteamCovers(metadata: fixture, images: fixture, cache: URLCache(memoryCapacity: 0, diskCapacity: 0))
            }
        #endif
        return BoosteroidSteamCovers()
    }()

    struct Key: Hashable, Sendable {
        let id: UInt32
        let context: BoosteroidSteamArt.Context
    }

    private struct Entry {
        let url: URL?
        let expires: Date
    }

    private let metadata: any HTTPTransport
    private let images: any HTTPTransport
    private let cache: URLCache
    private let now: @Sendable () -> Date
    private var entries: [Key: Entry] = [:]
    private var pending: [Key: [UUID: CheckedContinuation<URL?, Never>]] = [:]
    private var batch: Task<Void, Never>?
    private var batchID = UUID()
    private var active = Set<Key>()
    private var retryAt = Date.distantPast
    private var failures = 0
    private var imageRetryAt = Date.distantPast
    private var missingImages: [URL: Date] = [:]

    nonisolated static func configuration(cache: URLCache?) -> URLSessionConfiguration {
        let config = cache == nil ? URLSessionConfiguration.ephemeral : .default
        config.urlCache = cache
        config.requestCachePolicy = cache == nil ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 12
        config.httpMaximumConnectionsPerHost = 4
        return config
    }

    private nonisolated static func transport(cache: URLCache?) -> URLSessionHTTPTransport {
        let session = URLSession(configuration: configuration(cache: cache), delegate: BoosteroidRedirectPolicy(), delegateQueue: nil)
        return URLSessionHTTPTransport(session: session)
    }

    init(metadata: (any HTTPTransport)? = nil, images: (any HTTPTransport)? = nil,
         cache: URLCache = URLCache(memoryCapacity: 2 * 1024 * 1024, diskCapacity: 32 * 1024 * 1024,
                                    directory: URL.cachesDirectory.appending(path: "BoosteroidSteamArt")),
         now: @escaping @Sendable () -> Date = { Date() })
    {
        self.cache = cache
        self.metadata = metadata ?? Self.transport(cache: nil)
        self.images = images ?? Self.transport(cache: cache)
        self.now = now
    }

    func cover(for key: Key) async -> URL? {
        guard !Task.isCancelled else { return nil }
        if let entry = entries[key], entry.expires > now() {
            return entry.url
        }
        guard retryAt <= now() else { return nil }
        let waiter = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                pending[key, default: [:]][waiter] = continuation
                schedule()
            }
        } onCancel: {
            Task { await self.cancel(key, waiter: waiter) }
        }
    }

    private func cancel(_ key: Key, waiter: UUID) {
        guard let continuation = pending[key]?.removeValue(forKey: waiter) else { return }
        continuation.resume(returning: nil)
        if pending[key]?.isEmpty == true {
            pending[key] = nil
        }
        if pending.isEmpty || (!active.isEmpty && active.isDisjoint(with: pending.keys)) {
            stopBatch()
            schedule()
        }
    }

    private func stopBatch() {
        batchID = UUID()
        batch?.cancel()
        batch = nil
        active.removeAll()
    }

    private func schedule() {
        guard batch == nil, !pending.isEmpty else { return }
        let token = UUID()
        batchID = token
        batch = Task {
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return }
            await fetch(token: token)
        }
    }

    private func fetch(token: UUID) async {
        guard token == batchID, let context = pending.keys.first?.context else { return }
        active = Set(pending.keys.lazy.filter { $0.context == context }.prefix(32))
        let ids = Set(active.map(\.id))
        do {
            let request = try BoosteroidSteamArt.request(ids: ids, context: context)
            let (data, response) = try await metadata.data(for: request, maximumResponseSize: 1024 * 1024)
            guard token == batchID else { return }
            guard let http = response as? HTTPURLResponse, http.url == request.url, http.statusCode == 200 else {
                if let http = response as? HTTPURLResponse {
                    retryAt = Self.retryDate(http, now: now()) ?? .distantPast
                }
                throw URLError(.badServerResponse)
            }
            let covers = try BoosteroidSteamArt.covers(in: data, requested: ids)
            let date = now()
            let ttl = Self.lifetime(http)
            failures = 0
            entries = entries.filter { $0.value.expires > date }
            for key in active where pending[key] != nil {
                let url = covers[key.id]
                let lifetime = url == nil ? min(30, ttl) : ttl
                if entries.count >= 512, let oldest = entries.min(by: { $0.value.expires < $1.value.expires })?.key {
                    entries[oldest] = nil
                }
                if lifetime > 0 {
                    entries[key] = Entry(url: url, expires: date.addingTimeInterval(lifetime))
                }
                complete(key, url: url)
            }
        } catch {
            guard token == batchID else { return }
            failures = min(failures + 1, 6)
            retryAt = max(retryAt, now().addingTimeInterval(pow(2, Double(failures))))
            for key in Array(pending.keys) {
                complete(key, url: nil)
            }
        }
        active.removeAll()
        batch = nil
        schedule()
    }

    private func complete(_ key: Key, url: URL?) {
        guard let callers = pending.removeValue(forKey: key) else { return }
        for caller in callers.values {
            caller.resume(returning: url)
        }
    }

    private static func lifetime(_ response: HTTPURLResponse) -> TimeInterval {
        let directives = response.value(forHTTPHeaderField: "Cache-Control")?.lowercased()
            .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
        guard !directives.contains("no-store"), !directives.contains("no-cache") else { return 0 }
        let seconds = directives.first { $0.hasPrefix("max-age=") }.flatMap { Int($0.dropFirst(8)) } ?? 120
        let age = Int(response.value(forHTTPHeaderField: "Age") ?? "") ?? 0
        return max(0, min(3600, Double(seconds) - Double(max(0, age))))
    }

    private static func retryDate(_ response: HTTPURLResponse, now: Date) -> Date? {
        guard let value = response.value(forHTTPHeaderField: "Retry-After") else { return nil }
        if let seconds = UInt32(value) {
            return now.addingTimeInterval(Double(seconds))
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }

    func imageData(for url: URL) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard BoosteroidSteamArt.validatedID(url) != nil, imageRetryAt <= now(),
              (missingImages[url] ?? .distantPast) <= now() else { throw URLError(.resourceUnavailable) }
        let request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy)
        let (data, response) = try await images.data(for: request, maximumResponseSize: 4 * 1024 * 1024)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == url else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            if let date = Self.retryDate(http, now: now()) {
                imageRetryAt = max(imageRetryAt, date)
            } else if http.statusCode == 429 || http.statusCode == 503 {
                imageRetryAt = now().addingTimeInterval(30)
            } else if http.statusCode == 404 {
                if missingImages.count >= 256 {
                    missingImages.removeAll()
                }
                missingImages[url] = now().addingTimeInterval(60)
            }
            throw URLError(.badServerResponse)
        }
        return (data, response)
    }

    func clear() {
        stopBatch()
        for key in Array(pending.keys) {
            complete(key, url: nil)
        }
        entries.removeAll()
        missingImages.removeAll()
        cache.removeAllCachedResponses()
    }
}
