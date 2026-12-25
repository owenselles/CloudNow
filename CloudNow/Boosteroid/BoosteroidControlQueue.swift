import Foundation

/// One writer, with separate replaceable feedback slots. Only ordered controls count
/// against capacity. A button, neutral axis, or disconnect seals preceding movement.
@MainActor
final class BoosteroidControlQueue {
    struct Batch {
        var messages: [String]
        var confirmsText = false
        var motion: [String: Any]?
        var queued = ContinuousClock.now
        var timestamp: Int64?
        var expires: ContinuousClock.Instant?

        var pointerCopy: Data? {
            guard var motion, motion["action"] as? String == "move", motion["id_cmd"] is Int else { return nil }
            motion["from_udp"] = true
            return try? JSONSerialization.data(withJSONObject: motion)
        }
    }

    private let signal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
    var events: AsyncStream<Void> {
        signal.stream
    }

    private var controls: [Batch] = []
    private var report: Batch?
    private var repair: Batch?
    private var keyframe: Batch?
    private var pointerTimer: Task<Void, Never>?
    private var lastMove: ContinuousClock.Instant?
    var pointerInterval: Duration = .milliseconds(1)
    private(set) var peakAge = Duration.zero

    func clearFeedback() {
        report = nil
        repair = nil
        keyframe = nil
    }

    func finish() {
        clearFeedback()
        pointerTimer?.cancel()
        pointerTimer = nil
        lastMove = nil
        signal.continuation.yield()
        signal.continuation.finish()
    }

    func feedback(_ message: [String: Any], until deadline: ContinuousClock.Instant, timestamp: Int64? = nil) {
        guard let text = Self.encode(message) else { return }
        let batch = Batch(messages: [text], timestamp: timestamp, expires: deadline)
        switch message["action"] as? String {
        case "bitrate": report = batch
        case "lostkeyframe":
            repair = nil
            keyframe = batch
        case "lostpackets": repair = batch
        default: return
        }
        signal.continuation.yield()
    }

    static func encode(_ message: [String: Any]) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    func enqueue(_ batch: Batch) -> Bool {
        guard controls.count < 512 else { return false }
        controls.append(batch)
        signal.continuation.yield()
        return true
    }

    func enqueue(_ message: [String: Any]) -> Bool {
        let pointer = message["action"] as? String == "move"
        if pointer || Self.replaceableAxis(message) {
            for index in controls.indices.reversed() {
                guard let previous = controls[index].motion else { break }
                let wasMove = previous["action"] as? String == "move"
                guard pointer == wasMove else { break }
                if pointer {
                    var merged = message
                    for key in ["X", "Y", "offsetX", "offsetY"] {
                        merged[key] = (previous[key] as? Int ?? 0) + (message[key] as? Int ?? 0)
                    }
                    controls[index].motion = merged
                    return true
                }
                if previous["id"] as? Int == message["id"] as? Int, previous["axes"] as? Int == message["axes"] as? Int {
                    controls[index] = Batch(messages: [], motion: message)
                    return true
                }
            }
            return enqueue(Batch(messages: [], motion: message))
        }
        guard let text = Self.encode(message) else { return false }
        return enqueue(Batch(messages: [text]))
    }

    static func isRelease(_ message: [String: Any]) -> Bool {
        switch message["action"] as? String {
        case "button": message["value"] as? Int == 0 || message["isPressed"] as? Bool == false
        case "axes": !replaceableAxis(message)
        case "pad": message["hat"] as? Int == 0
        case "disconnected": true
        default: false
        }
    }

    private static func replaceableAxis(_ message: [String: Any]) -> Bool {
        guard message["action"] as? String == "axes", let axis = message["axes"] as? Int, let value = message["value"] as? Int else { return false }
        return value != (axis == 2 || axis == 5 ? -32767 : 0)
    }

    func next(at now: ContinuousClock.Instant = .now) -> Batch? {
        if var batch = controls.first {
            if let motion = batch.motion {
                if motion["action"] as? String == "move" {
                    // Flush before an edge instead of making a release wait for a timer.
                    if controls.count == 1, let lastMove, now < lastMove + pointerInterval {
                        if pointerTimer == nil {
                            let deadline = lastMove + pointerInterval
                            pointerTimer = Task { [weak self] in
                                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                                self?.pointerTimer = nil
                                self?.signal.continuation.yield()
                            }
                        }
                        return nil
                    }
                    lastMove = now
                }
                batch.messages = Self.encode(motion).map { [$0] } ?? []
            }
            controls.removeFirst()
            peakAge = max(peakAge, now - batch.queued)
            return batch
        }
        if let keyframe {
            self.keyframe = nil
            if let expires = keyframe.expires, now < expires {
                return keyframe
            }
        }
        if let repair {
            self.repair = nil
            if let expires = repair.expires, now < expires {
                return repair
            }
        }
        defer { report = nil }
        guard let report, let expires = report.expires, now < expires else { return nil }
        return report
    }

    func takePeakAge() -> Duration {
        defer { peakAge = .zero }
        return peakAge
    }
}
