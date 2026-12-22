import Foundation

/// A sliding window wider than eight maximum-size groups. Count arrivals once, including
/// parity arriving after a group has already been submitted to the decoder.
private nonisolated struct BoosteroidSequenceWindow {
    private var marks = [Int](repeating: -1, count: 2048)
    private var highest: Int?
    private var progress = 0
    private var received = 0

    mutating func insert(_ number: UInt16) -> Bool {
        let next: Int
        if let highest {
            next = highest + Int(Int16(bitPattern: number &- UInt16(truncatingIfNeeded: highest)))
            guard next > highest - marks.count else { return false }
        } else {
            next = Int(number) + 65536
        }
        let slot = next % marks.count
        guard marks[slot] != next else { return false }
        marks[slot] = next
        progress += max(0, next - (highest ?? (next - 1)))
        highest = max(next, highest ?? next)
        received += 1
        return true
    }

    mutating func sample() -> (count: Int, loss: Int) {
        defer { progress = 0; received = 0 }
        return (received, 100 * max(0, progress - received) / max(1, progress))
    }
}

nonisolated struct BoosteroidReception {
    struct Report: Sendable {
        let bitrate: Int
        let packetLoss: Int
        let frameLoss: Int
        let received: Int
        let decoded: Int
        let repaired: Int
        let peakGap: Duration
        let peakBlocked: Duration
        let peakProcessing: Duration
        let silence: Duration

        func message(time: Int64) -> [String: Any] {
            ["type": "stream", "action": "bitrate", "time": time, "rsBufSize": -1,
             "lossPacket": packetLoss, "lossFrame": frameLoss, "realBitrate": bitrate,
             "receivedFrames": received, "decodedFrames": decoded]
        }
    }

    private var packets = BoosteroidSequenceWindow()
    private var frames = BoosteroidSequenceWindow()
    private var start: ContinuousClock.Instant?
    private var lastArrival: ContinuousClock.Instant?
    private var payload = 0
    private var peakGap = Duration.zero
    var peakBlocked = Duration.zero
    var peakProcessing = Duration.zero
    var decoded = 0
    var repaired = 0

    mutating func record(sequence: UInt16, group: UInt16, bytes: Int, now: ContinuousClock.Instant) {
        guard packets.insert(sequence) else { return }
        if let lastArrival {
            peakGap = max(peakGap, now - lastArrival)
        }
        if start == nil {
            start = now
        }
        lastArrival = now
        payload += bytes
        _ = frames.insert(group)
    }

    mutating func sample(at now: ContinuousClock.Instant) -> Report? {
        guard let start, let lastArrival, now - start >= .seconds(1) else { return nil }
        let elapsed = (now - start).components
        let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
        let groups = frames.sample()
        let report = Report(bitrate: Int(Double(payload) * 8 / seconds), packetLoss: packets.sample().loss,
                            frameLoss: groups.loss, received: groups.count, decoded: decoded, repaired: repaired,
                            peakGap: peakGap, peakBlocked: peakBlocked, peakProcessing: peakProcessing, silence: now - lastArrival)
        self.start = now
        payload = 0
        decoded = 0
        repaired = 0
        peakGap = .zero
        peakBlocked = .zero
        peakProcessing = .zero
        return report
    }
}

/// Only a matching echo can supply RTT. Use the monotonic send instant, even if wall time changes.
nonisolated struct BoosteroidStreamRTT {
    private var pending: [(time: Int64, sent: ContinuousClock.Instant)] = []
    private var latest: (delay: Duration, at: ContinuousClock.Instant)?

    mutating func sent(_ time: Int64, at now: ContinuousClock.Instant) {
        pending.append((time, now))
        if pending.count > 4 {
            pending.removeFirst()
        }
    }

    mutating func echoed(_ time: Int64, at now: ContinuousClock.Instant) {
        guard let index = pending.firstIndex(where: { $0.time == time }) else { return }
        latest = (now - pending[index].sent, now)
        pending.removeFirst(index + 1)
    }

    func estimate(at now: ContinuousClock.Instant) -> Duration? {
        guard let latest, now - latest.at < .seconds(5) else { return nil }
        return latest.delay
    }
}
