import CommonCrypto
import Foundation

nonisolated struct BoosteroidMediaKey: Equatable, Sendable {
    let bytes: [UInt8]

    init(hex: String) throws {
        guard [32, 48, 64].contains(hex.utf8.count), hex.allSatisfy(\.isHexDigit) else { throw BoosteroidError.invalidResponse }
        var input = hex[...]
        var bytes: [UInt8] = []
        while !input.isEmpty {
            guard let byte = UInt8(input.prefix(2), radix: 16) else { throw BoosteroidError.invalidResponse }
            bytes.append(byte)
            input = input.dropFirst(2)
        }
        self.bytes = bytes
    }

    func decrypt(_ ciphertext: [UInt8], iv: [UInt8], length: Int) throws -> [UInt8] {
        guard iv.count == 16, !ciphertext.isEmpty, ciphertext.count.isMultiple(of: 16),
              (0 ... ciphertext.count).contains(length) else { throw BoosteroidError.invalidResponse }
        var plaintext = [UInt8](repeating: 0, count: ciphertext.count)
        var written = 0
        guard CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0, bytes, bytes.count, iv,
                      ciphertext, ciphertext.count, &plaintext, ciphertext.count, &written) == kCCSuccess,
            written >= length else { throw BoosteroidError.invalidResponse }
        return Array(plaintext.prefix(length))
    }
}

nonisolated struct BoosteroidAudioPackets {
    enum Entry: Equatable {
        case packet(Data, recovered: Bool = false)
        case conceal(UInt32)
    }

    private var lastSequence: UInt32?
    private var groupedFrames: UInt32?
    private var lastRTP: (sequence: UInt16, timestamp: UInt32, frames: UInt32)?

    private mutating func receiveRTP(_ bytes: [UInt8]) -> [Entry] {
        let payload = Data(bytes.dropFirst(12))
        guard let frames = BoosteroidOpusDecoder.framesInPacket(payload) else { return [] }
        let sequence = UInt16(bytes[2]) << 8 | UInt16(bytes[3])
        let timestamp = bytes[4 ..< 8].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let delta = lastRTP.map { Int(Int16(bitPattern: sequence &- $0.sequence)) } ?? 1
        guard delta > 0 else { return [] }
        defer { lastRTP = (sequence, timestamp, frames) }
        let current = Entry.packet(payload)
        guard let lastRTP, (2 ... 3).contains(delta) else { return [current] }
        let missing = UInt32(delta - 1)
        // RTP timestamps mark packet starts in 48 kHz samples, including across rollover.
        let elapsed = timestamp &- lastRTP.timestamp
        if timestamp == 0, lastRTP.timestamp == 0 {
            return [.conceal(missing * lastRTP.frames), current]
        }
        guard elapsed > lastRTP.frames else { return [current] }
        let gap = elapsed - lastRTP.frames
        guard gap.isMultiple(of: 120), gap >= missing * 120, gap <= missing * 960 else { return [current] }
        return [.conceal(gap), current]
    }

    mutating func receive(_ packet: Data, version: Int, key: BoosteroidMediaKey) throws -> [Entry] {
        let bytes = [UInt8](packet)
        guard (3 ... 8987).contains(bytes.count) else { return [] }
        if bytes[0] == 0x80, bytes[1] & 0x7F == 97, bytes.count > 12 {
            return receiveRTP(bytes)
        }
        guard version >= 5, bytes[0] == 1, bytes.count >= 9, bytes[1] & 2 != 0 else { return [] }
        let sequence = bytes[2 ..< 6].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let delta = lastSequence.map { Int32(bitPattern: sequence &- $0) } ?? 1
        guard delta > 0 else { return [] }
        let count = Int(bytes[1] >> 5)
        let encrypted = bytes[1] & 1 != 0
        var cursor = 6
        var entries: [Int: Data] = [:]
        guard count > 0 else { throw BoosteroidError.invalidResponse }
        for _ in 0 ..< count {
            guard cursor + 3 <= bytes.count else { throw BoosteroidError.invalidResponse }
            let age = Int(bytes[cursor] & 7)
            let length = Int(bytes[cursor + 1]) << 8 | Int(bytes[cursor + 2])
            let wireLength = encrypted ? (length + 15) & ~15 : length
            cursor += 3
            guard (1 ... 1275).contains(length), cursor + wireLength <= bytes.count, entries[age] == nil else { throw BoosteroidError.invalidResponse }
            let payload = Array(bytes[cursor ..< cursor + wireLength])
            cursor += wireLength
            if encrypted {
                let fields = [UInt32(bytes[1] & 31), 1, 0, sequence &- UInt32(age)].map(\.littleEndian)
                let iv = fields.withUnsafeBytes { Array($0) }
                entries[age] = try Data(key.decrypt(payload, iv: iv, length: length))
            } else {
                entries[age] = Data(payload)
            }
        }
        guard cursor == bytes.count else { throw BoosteroidError.invalidResponse }
        lastSequence = sequence
        let ages = (0 ... min(7, Int(delta) - 1)).reversed()
        let concealHistory = delta <= 8 && ages.filter { $0 > 0 && entries[$0] == nil }.count <= 2
        // Grouped audio has no sample timestamp. Use the most recent packet's
        // duration, including recovered copies, and forget it after a long gap.
        if delta > 8 {
            groupedFrames = nil
        }
        // On startup the current packet may be missing but an older copy can
        // still establish a duration. Do not replay copies before the anchor.
        if groupedFrames == nil, let newest = entries.keys.min(), let packet = entries[newest] {
            groupedFrames = BoosteroidOpusDecoder.framesInPacket(packet)
        }
        var result: [Entry] = []
        for age in ages {
            if let data = entries[age] {
                if let frames = BoosteroidOpusDecoder.framesInPacket(data) {
                    groupedFrames = frames
                }
                result.append(.packet(data, recovered: age > 0))
            } else if age == 0 || concealHistory, let frames = groupedFrames {
                result.append(.conceal(frames))
            }
        }
        return result
    }
}

nonisolated struct BoosteroidVideoPackets {
    static let datagramSize = 1420
    static let lifetime = Duration.milliseconds(100)
    static let requestLimit = 32

    private struct Group {
        let base: UInt16
        let arrival: ContinuousClock.Instant
        let dataCount: Int
        let totalCount: Int
        var shards: [Int: [UInt8]] = [:]
    }

    private var groups: [UInt16: Group] = [:]
    private var expected: UInt16?
    private var nextSequence: UInt16?
    private var requested = Set<UInt16>()
    private(set) var needsKeyframe = false
    var reception = BoosteroidReception()

    private var blockedSince: ContinuousClock.Instant? {
        groups.values.lazy.map(\.arrival).min()
    }

    private mutating func reset(at id: UInt16) {
        expected = id
        nextSequence = nil
        groups.removeAll(keepingCapacity: true)
        requested.removeAll(keepingCapacity: true)
        needsKeyframe = true
    }

    /// Also driven by a timer so a missing tail cannot wait indefinitely for another datagram.
    mutating func expire(at now: ContinuousClock.Instant) {
        guard let expected, let since = blockedSince else { return }
        reception.peakBlocked = max(reception.peakBlocked, now - since)
        guard now - since >= Self.lifetime else { return }
        let furthest = groups.keys.map { $0 &- expected }.max() ?? 0
        reset(at: expected &+ furthest &+ 1)
    }

    /// Request the head of the reorder window once. A completely skipped group needs
    /// reliable sequence boundaries on both sides. Never expand an arbitrary wire gap.
    mutating func repair(at now: ContinuousClock.Instant, rtt: Duration?) -> (sequences: [UInt16], deadline: ContinuousClock.Instant)? {
        expire(at: now)
        guard let expected, let since = blockedSince else { return nil }
        let deadline = since + Self.lifetime - (rtt ?? .milliseconds(20))
        guard now < deadline, now - since >= .milliseconds(5) else { return nil }
        let missing: [UInt16]
        if let group = groups[expected] {
            guard groups.count > 1 || group.shards[group.totalCount - 1] != nil || now - since >= .milliseconds(20) else { return nil }
            missing = (0 ..< group.dataCount).compactMap { group.shards[$0] == nil ? group.base &+ UInt16($0) : nil }
        } else {
            guard let nextSequence, let first = groups.keys.min(by: { $0 &- expected < $1 &- expected }), let group = groups[first] else { return nil }
            let count = Int(group.base &- nextSequence)
            guard (Int(first &- expected) ... Self.requestLimit).contains(count) else { return nil }
            missing = (0 ..< count).map { nextSequence &+ UInt16($0) }
        }
        guard !missing.isEmpty, missing.count <= Self.requestLimit else { return nil }
        let fresh = missing.filter { !requested.contains($0) }
        guard !fresh.isEmpty, requested.count + fresh.count <= Self.requestLimit else { return nil }
        requested.formUnion(fresh)
        return (fresh, deadline)
    }

    mutating func receive(_ packet: Data, key: BoosteroidMediaKey, now: ContinuousClock.Instant = .now) throws -> [Data] {
        guard packet.count == Self.datagramSize, !packet.starts(with: "BSTRPMTU".utf8) else { return [] }
        let bytes = [UInt8](packet)
        func word(_ offset: Int) -> Int {
            Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
        }
        let groupID = UInt16(word(2))
        let index = word(4), dataCount = word(6), total = word(8)
        guard dataCount > 0, total >= dataCount, total <= 255, index < total else { return [] }
        let sequence = UInt16(word(0))
        let base = sequence &- UInt16(index)
        let bytesReceived = index < dataCount ? word(10) : 0
        guard bytesReceived <= 1408 else { return [] }
        if let group = groups[groupID] {
            guard group.base == base, group.dataCount == dataCount, group.totalCount == total else { return [] }
        }
        reception.record(sequence: sequence, group: groupID, bytes: bytesReceived, now: now)
        if !groups.isEmpty {
            expire(at: now)
        }
        if let expected {
            let distance = Int16(bitPattern: groupID &- expected)
            guard distance >= 0 else { return [] }
            if distance >= 8 {
                reset(at: groupID)
            }
        } else {
            expected = groupID
        }
        if groups[groupID] == nil {
            groups[groupID] = Group(base: base, arrival: now, dataCount: dataCount, totalCount: total)
        }
        guard groups[groupID]?.shards[index] == nil else { return [] }
        groups[groupID]?.shards[index] = Array(bytes[10...])
        var units: [Data] = []
        while let next = expected, let group = groups[next], group.shards.count >= group.dataCount {
            // The parity solver deliberately caps work. Leave an unsolved group
            // eligible for direct repair until its original deadline.
            guard let shards = BoosteroidShardRepair.dataShards(group.shards, dataCount: group.dataCount, total: group.totalCount) else { break }
            groups.removeValue(forKey: next)
            expected = next &+ 1
            nextSequence = group.base &+ UInt16(group.totalCount)
            let retried = requested.contains { $0 &- group.base < UInt16(group.totalCount) }
            if groups.isEmpty {
                requested.removeAll(keepingCapacity: true)
            }
            var unit = Data()
            for (index, shard) in shards.enumerated() {
                var iv = [UInt8](repeating: 0, count: 16)
                iv[6] = UInt8(truncatingIfNeeded: next)
                iv[7] = UInt8(next >> 8)
                iv[14] = UInt8(index)
                let length = Int(shard[0]) | Int(shard[1]) << 8
                try unit.append(contentsOf: key.decrypt(Array(shard.dropFirst(2)), iv: iv, length: length))
            }
            if group.shards.keys.contains(where: { $0 >= group.dataCount }) || retried {
                reception.repaired += 1
            }
            units.append(unit)
        }
        return units
    }

    mutating func takeKeyframeRequest() -> Bool {
        defer { needsKeyframe = false }
        return needsKeyframe
    }
}

/// Recover the missing systematic rows from the available Cauchy parity rows over GF(256).
nonisolated enum BoosteroidShardRepair {
    private static let exponents: [UInt8] = {
        var x = 1
        var table: [UInt8] = []
        for _ in 0 ..< 255 {
            table.append(UInt8(x))
            x <<= 1
            if x & 256 != 0 {
                x ^= 0x11D
            }
        }
        return table + table
    }()

    private static let logs: [Int] = {
        var table = [Int](repeating: 0, count: 256)
        for i in 0 ..< 255 {
            table[Int(exponents[i])] = i
        }
        return table
    }()

    private static func mul(_ a: UInt8, _ b: UInt8) -> UInt8 {
        a == 0 || b == 0 ? 0 : exponents[logs[Int(a)] + logs[Int(b)]]
    }

    private static func inverse(_ value: UInt8) -> UInt8 {
        exponents[255 - logs[Int(value)]]
    }

    static func dataShards(_ received: [Int: [UInt8]], dataCount: Int, total: Int) -> [[UInt8]]? {
        guard dataCount > 0, total >= dataCount, total <= 255,
              let width = received.values.first?.count, width > 0, width <= 1410,
              received.allSatisfy({ (0 ..< total).contains($0.key) && $0.value.count == width }) else { return nil }
        let missing = (0 ..< dataCount).filter { received[$0] == nil }
        if missing.isEmpty {
            return (0 ..< dataCount).compactMap { received[$0] }
        }
        // Bound per-datagram work under severe loss. A keyframe can restart the decoder.
        guard missing.count <= 8 else { return nil }
        let parity = received.keys.filter { $0 >= dataCount }.sorted().prefix(missing.count)
        guard parity.count == missing.count else { return nil }
        var equations: [[UInt8]] = []
        for row in parity {
            func coefficient(_ col: Int) -> UInt8 {
                inverse(UInt8((row - dataCount) ^ (total - dataCount + col)))
            }
            var residual = received[row]!
            for col in 0 ..< dataCount {
                guard let known = received[col] else { continue }
                let scale = coefficient(col)
                for i in residual.indices {
                    residual[i] ^= mul(scale, known[i])
                }
            }
            equations.append(missing.map(coefficient) + residual)
        }
        for col in missing.indices {
            guard let pivot = (col ..< missing.count).first(where: { equations[$0][col] != 0 }) else { return nil }
            equations.swapAt(col, pivot)
            let scale = inverse(equations[col][col])
            let normalized = equations[col].map { mul($0, scale) }
            equations[col] = normalized
            for row in equations.indices where row != col {
                let factor = equations[row][col]
                for i in normalized.indices {
                    equations[row][i] ^= mul(factor, normalized[i])
                }
            }
        }
        var data = received
        for (row, col) in missing.enumerated() {
            data[col] = Array(equations[row].suffix(width))
        }
        return (0 ..< dataCount).compactMap { data[$0] }
    }
}
