@testable import CloudNow
import Foundation
import Synchronization
import Testing

private nonisolated struct QualityFlow: BoosteroidMediaFlow {
    var packets: [Data] = []

    func run(socket _: any BoosteroidControlSocket, receive: @escaping @Sendable (Data) async throws -> Void) async throws {
        for packet in packets {
            try await receive(packet)
        }
    }
}

extension BoosteroidIntegrationTests {
    @Test func bitrateLimitsAndHardwareCodecGatesAreIndependentOfSize() throws {
        for invalid in [Int.min, -1, 0, 1, 2, 81, Int.max] {
            #expect(BoosteroidBitrate(invalid) == .automatic)
        }
        for rate in 3 ... 80 {
            #expect(BoosteroidBitrate(rate).bitsPerSecond == rate * 1_000_000)
        }
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(BoosteroidSessionQuality(mode: .fullHD, defaults: defaults, hardwareHEVC: true).codec == .avc)
        #expect(BoosteroidSessionQuality(mode: .ultraHD, defaults: defaults, hardwareHEVC: true).codec == .hevc)
        defaults.set("hevc", forKey: BoosteroidCodecPreference.preferenceKey)
        defaults.set(37, forKey: BoosteroidBitrate.preferenceKey)
        let selected = BoosteroidSessionQuality(mode: .fullHD, defaults: defaults, hardwareHEVC: true)
        #expect(selected.codec == .hevc)
        #expect(selected.bitrate.bitsPerSecond == 37_000_000)
        #expect(BoosteroidSessionQuality(mode: .fullHD, defaults: defaults, hardwareHEVC: false).codec == .avc)
        defaults.set("avc", forKey: BoosteroidCodecPreference.preferenceKey)
        #expect(BoosteroidSessionQuality(mode: .ultraHD, defaults: defaults, hardwareHEVC: true).codec == .avc)
    }

    @Test func resettingBoosteroidClearsItsQualityOverridesOnly() async {
        let preferences = CredentialResetTestPreferences()
        let store = AppPersistenceStore(preferences: preferences, cacheDirectory: nil, boosteroidCredentialStore: CredentialResetTestSecureStore())
        preferences.setString("37", forKey: BoosteroidBitrate.preferenceKey)
        preferences.setString("hevc", forKey: BoosteroidCodecPreference.preferenceKey)
        preferences.setString(BoosteroidMode.quadHD.rawValue, forKey: BoosteroidMode.preferenceKey)
        preferences.setString("unchanged", forKey: "gfn.test")
        _ = await store.clearPersistentData(for: .boosteroid)
        #expect(preferences.keys() == ["gfn.test"])
    }

    @Test func serverDecisionAcceptsAVCFallbackAndPreservesOptionalMetadata() throws {
        let reply = try BoosteroidSessionDecision(value: #"{"proto":5,"codec":"H264","hdr":false,"framerate":120,"svc":2,"mtu":1420,"mouse_drv":true,"future":1}"#, offered: .hevc)
        #expect(reply.codec == .avc && reply.frameRate == 120)
        #expect(reply.version == 5 && reply.svc == 2 && reply.mtu == 1420 && reply.mouseDriver)
        let hevc = try BoosteroidSessionDecision(value: ["proto": 5, "codec": "h265"], offered: .hevc)
        #expect(hevc.codec == .hevc && hevc.frameRate == nil && hevc.mtu == nil)
        for invalid in [#"{"proto":true,"codec":"h264"}"#, #"{"proto":0,"codec":"h264"}"#, #"{"proto":5,"codec":"h265"}"#,
                        #"{"proto":5,"codec":"av1"}"#, #"{"proto":5,"codec":"h264","hdr":true}"#]
        {
            #expect(throws: BoosteroidError.invalidResponse) {
                try BoosteroidSessionDecision(value: invalid, offered: .avc)
            }
        }
        #expect(throws: BoosteroidError.unsupportedVideoPacketSize(1200)) {
            try BoosteroidSessionDecision(value: ["proto": 5, "codec": "h264", "mtu": 1200], offered: .avc)
        }
    }

    @MainActor @Test func statusAndConfirmedLiveChangesShareTheSameCeiling() async throws {
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let quality = BoosteroidSessionQuality(mode: .fullHD, defaults: defaults)
        let status = #"{"type":"stream","action":"getstatus"}"#
        let socket = FixtureSocket([status, status])
        let transport = BoosteroidNativeTransport(socket: socket, mode: .fullHD, present: { _ in }, menu: {}, ready: {}, failure: { Issue.record("Control failed") }, controllers: { [] }, quality: quality)
        #expect(!transport.requestQuality(.init(40)))
        let running = Task { try await transport.run() }
        defer { transport.stop(); running.cancel() }
        func offers() -> [[String: Any]] {
            socket.messages.compactMap { $0["params"] as? [String: Any] }
        }
        try await waitUntil { offers().count == 2 }
        let initial = try #require(offers().first)
        #expect(initial["proto"] as? Int == 5 && initial["type"] as? String == "tvOS")
        #expect(initial["codec"] as? String == "h264" && initial["hdr"] as? Bool == false)
        #expect(initial["framerate_max"] as? Int == 60)
        for key in ["mtu", "framerate_test", "bitrate_test", "cursor_zip"] {
            #expect(initial[key] == nil)
        }
        #expect(!transport.requestQuality(.init(50), size: .quadHD))
        #expect(transport.quality.bitrate == .automatic)
        transport.setPresence(visible: true, focused: false)
        transport.setPresence(visible: true, focused: false)
        transport.setPresence(visible: true, focused: true)
        for (index, rate) in [40, 40, 80, 0].enumerated() {
            #expect(transport.requestQuality(.init(rate)))
            socket.inject(status)
            try await waitUntil { offers().count == 3 + index }
        }
        #expect(offers().compactMap { $0["bitrate_max"] as? Int } == [0, 0, 40_000_000, 40_000_000, 80_000_000, 0])
        let limits = socket.messages.filter { $0["action"] as? String == "bitrate_max" }
        #expect(limits.compactMap { $0["value"] as? Int } == [40_000_000, 80_000_000, 0])
        #expect(socket.messages.compactMap { $0["is_focus"] as? Bool } == [true, false, true])
        await transport.stop().value
        #expect(!transport.requestQuality(.init(30)))
        #expect(transport.quality.bitrate == .automatic)
    }

    @MainActor @Test func duplicateNegotiationAndMetadataDoNotReopenPorts() async throws {
        let key = #"{"type":"stream","action":"key","value":"00000000000000000000000000000000"}"#
        let endpoint = #"{"type":"settings","action":"udpforward","ip":"127.0.0.1","audioport":9001,"videoport":9002}"#
        let status = #"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5}}"#
        let socket = FixtureSocket([endpoint, key, status, key, endpoint, status,
                                    #"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5,"framerate":59.94}}"#])
        let ports = Mutex<[UInt16]>([])
        let transport = BoosteroidNativeTransport(socket: socket, mode: .fullHD, present: { _ in }, menu: {}, ready: {}, failure: { Issue.record("Media failed") }, controllers: { [] }, makeFlow: { _, port in
            ports.withLock { $0.append(port) }
            return QualityFlow()
        })
        let running = Task { try await transport.run() }
        defer { transport.stop(); running.cancel() }
        try await waitUntil { transport.decision?.frameRate == 59.94 }
        #expect(ports.withLock { $0 } == [9002, 9001])
        socket.inject(#"{"type":"settings","action":"udpforward","ip":"127.0.0.1","audioport":9101,"videoport":9102}"#)
        try await waitUntil { ports.withLock { $0.count == 4 } }
        #expect(ports.withLock { $0 } == [9002, 9001, 9102, 9101])
    }

    @Test(arguments: [false, true])
    func videoProbesNeverReachPacketAccounting(buffered: Bool) async throws {
        let probe = Data("BSTRPMTU".utf8)
        let packet = Data(repeating: 1, count: 1420)
        let flow = QualityFlow(packets: [probe, probe + Data(count: 1412), Data(count: 1400), packet, Data(count: 1440)])
        let stats = BoosteroidDatagramStats()
        let seen = Mutex<[Data]>([])
        try await flow.runVideo(socket: FixtureSocket([]), buffered: buffered, stats: stats) { data, _ in
            seen.withLock { $0.append(data) }
        }
        #expect(seen.withLock { $0 } == [packet])
        let sizes = stats.snapshot
        #expect(sizes.probes == 2 && sizes.largestProbe == 1420)
        #expect(sizes.smaller == 1 && sizes.larger == 1 && sizes.expected == 1)
    }
}
