import CoreMedia
import Foundation
import Synchronization
import VideoToolbox

nonisolated struct BoosteroidBitrate: Equatable, Sendable {
    static let preferenceKey = "boosteroid.stream.bitrateMbps"
    static let range = 3 ... 80
    static let automatic = Self(0)
    let mbps: Int

    init(_ value: Int) {
        mbps = Self.range.contains(value) ? value : 0
    }

    var bitsPerSecond: Int {
        mbps * 1_000_000
    }

    @MainActor var label: String {
        mbps == 0 ? L10n.text("automatic") : "\(mbps) Mbps"
    }
}

nonisolated enum BoosteroidCodecPreference: String, CaseIterable {
    case automatic, avc, hevc
    static let preferenceKey = "boosteroid.stream.codec"

    static var hardwareHEVC: Bool {
        VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
    }

    func resolve(mode: BoosteroidMode, hardwareHEVC: Bool) -> BoosteroidVideoCodec {
        guard hardwareHEVC else { return .avc }
        switch self {
        case .automatic: return mode.codec
        case .avc: return .avc
        case .hevc: return .hevc
        }
    }

    @MainActor var label: String {
        switch self {
        case .automatic: L10n.text("automatic")
        case .avc: "AVC (H.264)"
        case .hevc: "HEVC (H.265)"
        }
    }
}

nonisolated struct BoosteroidSessionQuality: Equatable, Sendable {
    let codec: BoosteroidVideoCodec
    var bitrate: BoosteroidBitrate

    init(mode: BoosteroidMode, defaults: UserDefaults = .standard, hardwareHEVC: Bool = BoosteroidCodecPreference.hardwareHEVC) {
        let preference = defaults.string(forKey: BoosteroidCodecPreference.preferenceKey).flatMap(BoosteroidCodecPreference.init(rawValue:)) ?? .automatic
        codec = preference.resolve(mode: mode, hardwareHEVC: hardwareHEVC)
        bitrate = BoosteroidBitrate(defaults.integer(forKey: BoosteroidBitrate.preferenceKey))
    }

    var status: [String: Any] {
        ["type": "stream", "action": "status", "value": "ok",
         "params": ["ver": "2.6.9", "proto": 5, "type": "tvOS", "gpu": "Apple", "codec": codec.rawValue,
                    "hdr": false, "framerate_max": 60, "bitrate_max": bitrate.bitsPerSecond]]
    }
}

nonisolated struct BoosteroidSessionDecision: Equatable, Sendable {
    let codec: BoosteroidVideoCodec
    let version: Int
    let frameRate: Double?
    let svc: Int?
    let mtu: Int?
    let mouseDriver: Bool

    init(value: Any?, offered: BoosteroidVideoCodec) throws {
        let decoded: Any? = if let string = value as? String {
            try JSONSerialization.jsonObject(with: Data(string.utf8))
        } else {
            value
        }
        guard let fields = decoded as? [String: Any] else { throw BoosteroidError.invalidResponse }
        func number(_ name: String) -> NSNumber? {
            guard let value = fields[name] as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID() else { return nil }
            return value
        }
        guard let name = fields["codec"] as? String, let codec = BoosteroidVideoCodec(rawValue: name.lowercased()),
              codec == .avc || offered == .hevc,
              let version = number("proto") as? Int, version > 0 else { throw BoosteroidError.invalidResponse }
        if let hdr = fields["hdr"], !(hdr is NSNull) {
            guard let value = hdr as? Bool, !value else { throw BoosteroidError.invalidResponse }
        }
        self.codec = codec
        self.version = version
        frameRate = number("framerate")?.doubleValue
        svc = number("svc") as? Int
        mouseDriver = fields["mouse_drv"] as? Bool ?? false
        mtu = number("mtu") as? Int
        if let mtu, mtu != 0, mtu != BoosteroidVideoPackets.datagramSize {
            throw BoosteroidError.unsupportedVideoPacketSize(mtu)
        }
    }
}

/// Keep media size samples separate from packet-loss accounting. A probe can be
/// exactly the same length as a picture shard, including on an established flow.
final nonisolated class BoosteroidDatagramStats: Sendable {
    struct Snapshot: Sendable {
        var probes = 0
        var largestProbe = 0
        var smaller = 0
        var expected = 0
        var larger = 0
    }

    private let state = Mutex(Snapshot())

    var snapshot: Snapshot {
        state.withLock { $0 }
    }

    func accepts(_ data: Data) -> Bool {
        let probe = data.starts(with: "BSTRPMTU".utf8)
        return state.withLock { stats in
            if probe {
                stats.probes += 1
                stats.largestProbe = max(stats.largestProbe, data.count)
            } else if data.count < BoosteroidVideoPackets.datagramSize {
                stats.smaller += 1
            } else if data.count > BoosteroidVideoPackets.datagramSize {
                stats.larger += 1
            } else {
                stats.expected += 1
                return true
            }
            return false
        }
    }
}
