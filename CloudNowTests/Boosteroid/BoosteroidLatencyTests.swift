@testable import CloudNow
import Foundation
import Synchronization
import Testing

private func shard(_ sequence: UInt16, group: UInt16, index: UInt16 = 0, count: UInt16 = 1, parity: UInt16 = 0) -> Data {
    var packet = Data(repeating: 0, count: 1420)
    for (i, word) in [sequence, group, index, count, count + parity, 1].enumerated() {
        packet[2 * i] = UInt8(truncatingIfNeeded: word)
        packet[2 * i + 1] = UInt8(word >> 8)
    }
    return packet
}

extension BoosteroidIntegrationTests {
    @Test func missingSequenceWrapsAndOnlyTimelyRepairUnblocksTheWindow() throws {
        let start = ContinuousClock.now
        let key = try BoosteroidMediaKey(hex: String(repeating: "0", count: 32))
        var video = BoosteroidVideoPackets()
        _ = try video.receive(shard(65534, group: 65534), key: key, now: start)
        let ahead = shard(1, group: 0)
        let blocked = try video.receive(ahead, key: key, now: start)
        #expect(blocked.isEmpty)
        let reordered = video.repair(at: start + .milliseconds(3), rtt: nil)
        #expect(reordered == nil)
        let slow = video.repair(at: start + .milliseconds(10), rtt: .milliseconds(90))
        #expect(slow == nil)
        let request = video.repair(at: start + .milliseconds(10), rtt: .milliseconds(30))
        #expect(request?.sequences == [65535, 0])
        _ = try video.receive(ahead, key: key, now: start + .milliseconds(20))
        let duplicate = video.repair(at: start + .milliseconds(25), rtt: nil)
        #expect(duplicate == nil)
        _ = try video.receive(shard(0, group: 65535, index: 1, count: 2), key: key, now: start + .milliseconds(40))
        let repaired = try video.receive(shard(65535, group: 65535, count: 2), key: key, now: start + .milliseconds(45))
        #expect(repaired.count == 2)
        #expect(video.reception.repaired == 1)
        #expect(!video.needsKeyframe)
    }

    @Test func silentTailExpiresWithoutAnotherDatagramAndRejectsLateRepair() throws {
        let key = try BoosteroidMediaKey(hex: String(repeating: "0", count: 32))
        let start = ContinuousClock.now
        var video = BoosteroidVideoPackets()
        _ = try video.receive(shard(42, group: 8, count: 2), key: key, now: start)
        let early = video.repair(at: start + .milliseconds(10), rtt: nil)
        #expect(early == nil)
        let tail = video.repair(at: start + .milliseconds(21), rtt: nil)
        #expect(tail?.sequences == [43])
        let expired = video.repair(at: start + .milliseconds(100), rtt: nil)
        #expect(expired == nil)
        let keyframe = video.takeKeyframeRequest()
        #expect(keyframe)
        let late = try video.receive(shard(43, group: 8, index: 1, count: 2), key: key, now: start + .milliseconds(110))
        #expect(late.isEmpty)
        #expect(!video.needsKeyframe)
    }

    @Test func parityAndReorderingBeatRetransmissionAndBurstsStayBounded() throws {
        let key = try BoosteroidMediaKey(hex: String(repeating: "0", count: 32))
        let start = ContinuousClock.now
        var video = BoosteroidVideoPackets()
        // For a single systematic row the first parity coefficient is one.
        let repaired = try video.receive(shard(3, group: 0, index: 1, parity: 1), key: key, now: start)
        #expect(repaired.count == 1)
        _ = try video.receive(shard(5, group: 2), key: key, now: start)
        let restored = try video.receive(shard(4, group: 1), key: key, now: start + .milliseconds(2))
        #expect(restored.count == 2)
        let unnecessary = video.repair(at: start + .milliseconds(10), rtt: nil)
        #expect(unnecessary == nil)
        _ = try video.receive(shard(1000, group: 4), key: key, now: start + .milliseconds(12))
        let implausible = video.repair(at: start + .milliseconds(25), rtt: nil)
        #expect(implausible == nil)
        _ = try video.receive(shard(1007, group: 11), key: key, now: start + .milliseconds(30))
        #expect(video.needsKeyframe)
        let sample = video.reception.sample(at: start + .seconds(1))
        let report = try #require(sample)
        #expect(report.bitrate == 32)
        #expect(report.repaired == 1)
    }

    @Test func receptionCountsUniqueArrivalsAcrossWrapAndSamplesActualElapsedTime() throws {
        let start = ContinuousClock.now
        var stats = BoosteroidReception()
        stats.record(sequence: 65534, group: 65535, bytes: 10, now: start)
        stats.record(sequence: 1, group: 1, bytes: 20, now: start + .milliseconds(1))
        stats.record(sequence: 0, group: 1, bytes: 30, now: start + .milliseconds(2))
        stats.record(sequence: 0, group: 1, bytes: 30, now: start + .milliseconds(3))
        stats.decoded = 1
        let early = stats.sample(at: start + .milliseconds(999))
        #expect(early == nil)
        let sample = stats.sample(at: start + .seconds(2))
        let report = try #require(sample)
        let message = report.message(time: 100)
        #expect(message["type"] as? String == "stream" && message["action"] as? String == "bitrate")
        #expect(message["time"] as? Int64 == 100)
        #expect(message["rsBufSize"] as? Int == -1)
        #expect(message["realBitrate"] as? Int == 240)
        #expect(message["receivedFrames"] as? Int == 2)
        #expect(message["decodedFrames"] as? Int == 1)
        #expect(message["lossFrame"] as? Int == 33)
        #expect(message["lossPacket"] as? Int == 25)
        let next = stats.sample(at: start + .seconds(3))
        let silent = try #require(next)
        #expect(silent.bitrate == 0 && silent.received == 0 && silent.decoded == 0)
        #expect(silent.silence > .seconds(2))
    }

    @Test func echoesMustMatchRecentSentReports() {
        let start = ContinuousClock.now
        var rtt = BoosteroidStreamRTT()
        rtt.sent(123, at: start)
        rtt.echoed(0, at: start)
        #expect(rtt.estimate(at: start) == nil)
        rtt.echoed(123, at: start + .milliseconds(35))
        rtt.echoed(123, at: start + .milliseconds(55))
        #expect(rtt.estimate(at: start + .seconds(1)) == .milliseconds(35))
        #expect(rtt.estimate(at: start + .seconds(6)) == nil)
    }

    @MainActor @Test func motionCoalescingPreservesNeutralAndEdgesAheadOfFeedback() throws {
        let queue = BoosteroidControlQueue()
        defer { queue.finish() }
        let now = ContinuousClock.now
        for time in 1 ... 550 {
            queue.feedback(["action": "bitrate"], until: now + .seconds(1), timestamp: Int64(time))
            _ = queue.enqueue(["action": "axes", "id": 2, "axes": 3, "value": time])
        }
        queue.feedback(["action": "lostpackets"], until: now + .milliseconds(50))
        _ = queue.enqueue(["action": "axes", "id": 2, "axes": 3, "value": 0])
        _ = queue.enqueue(["action": "axes", "id": 2, "axes": 3, "value": 7])
        _ = queue.enqueue(["action": "button", "id": 2, "value": 0])
        _ = queue.enqueue(["action": "disconnected", "id": 2])
        var sent: [[String: Any]] = []
        while let batch = queue.next(at: now) {
            let text = try #require(batch.messages.first)
            try sent.append(#require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]))
        }
        #expect(sent.compactMap { $0["value"] as? Int } == [550, 0, 7, 0])
        #expect(sent.compactMap { $0["action"] as? String } == ["axes", "axes", "axes", "button", "disconnected", "lostpackets", "bitrate"])
        queue.feedback(["action": "lostpackets"], until: now)
        #expect(queue.next(at: now) == nil)
    }

    @MainActor @Test func pointerDeltasAccumulateAndFlushBeforeMouseUp() throws {
        let queue = BoosteroidControlQueue()
        defer { queue.finish() }
        let now = ContinuousClock.now
        queue.pointerInterval = .milliseconds(5)
        for id in 1 ... 3 {
            _ = queue.enqueue(["action": "move", "id_cmd": id, "X": 1, "offsetX": 1, "Y": -2, "offsetY": -2])
            if id == 1 {
                _ = queue.next(at: now)
            }
        }
        #expect(queue.next(at: now + .milliseconds(2)) == nil)
        _ = queue.enqueue(["action": "button", "isPressed": false])
        let batch = queue.next(at: now + .milliseconds(3))
        let copy = try #require(batch?.pointerCopy)
        let udp = try #require(JSONSerialization.jsonObject(with: copy) as? [String: Any])
        #expect(udp["from_udp"] as? Bool == true)
        #expect(udp["id_cmd"] as? Int == 3)
        let motion = batch?.motion
        #expect(motion?["from_udp"] == nil)
        #expect(motion?["X"] as? Int == 2 && motion?["offsetY"] as? Int == -4)
        #expect(motion?["id_cmd"] as? Int == 3)
        #expect(queue.next(at: now)?.messages.first?.contains("button") == true)
    }

    @Test func tooManyMissingParityRowsStayEligibleForLimitedDirectRepair() throws {
        let start = ContinuousClock.now
        let key = try BoosteroidMediaKey(hex: String(repeating: "0", count: 32))
        var video = BoosteroidVideoPackets()
        for index in UInt16(9) ..< 18 {
            _ = try video.receive(shard(index, group: 7, index: index, count: 9, parity: 9), key: key, now: start)
        }
        let repair = video.repair(at: start + .milliseconds(10), rtt: .milliseconds(30))
        #expect(repair?.sequences == Array(UInt16(0) ..< 9))
        #expect(!video.needsKeyframe)
    }

    @MainActor @Test func replacingMediaInvalidatesAllQueuedFeedbackButKeepsButtonReleases() {
        let queue = BoosteroidControlQueue()
        defer { queue.finish() }
        let deadline = ContinuousClock.now + .seconds(1)
        queue.feedback(["action": "lostkeyframe"], until: deadline)
        queue.feedback(["action": "lostpackets", "value": [1]], until: deadline)
        queue.feedback(["action": "bitrate"], until: deadline, timestamp: 100)
        _ = queue.enqueue(["action": "button", "value": 0])
        queue.clearFeedback()
        #expect(queue.next()?.messages.first?.contains("button") == true)
        #expect(queue.next() == nil)
    }

    @Test func sameTierGatewayRankingExcludesHandshakeTime() async throws {
        let rest = RecordingHTTPTransport { _, _ in .init(json: #"{"data":{"queryString":"s=a%2Bb%3D"}}"#) }
        let allocation = BoosteroidAllocation(api: .init(transport: rest), tokens: tokens, accountID: "fixture", gameID: 9, measureGateway: { url in
            if url.host == "fast-open.invalid" {
                return .milliseconds(90)
            }
            try await Task.sleep(for: .milliseconds(10))
            return .milliseconds(12)
        })
        let start = BoosteroidAllocation.Start(sessionId: "owned", gateways: [.init(address: "fast-open.invalid", priority: true), .init(address: "low-rtt.invalid", priority: true)])
        let url = try await allocation.controlURL(for: start, width: 1920, height: 1080)
        #expect(url.host == "low-rtt.invalid")
    }
}

private nonisolated struct LatencyFlow: BoosteroidMediaFlow {
    let packets: [Data]
    func run(socket _: any BoosteroidControlSocket, receive: @escaping @Sendable (Data) async throws -> Void) async throws {
        for packet in packets {
            try await receive(packet)
        }
    }
}

extension BoosteroidIntegrationTests {
    @Test func bufferedVideoPreservesOrderedDatagramsAndRejectsOtherSizes() async throws {
        let packets = [shard(1, group: 4), Data([2]), shard(3, group: 5)]
        let seen = Mutex<[Data]>([])
        let flow = LatencyFlow(packets: packets)
        try await flow.runVideo(socket: FixtureSocket([]), buffered: true) { data, _ in
            seen.withLock { $0.append(data) }
        }
        let result = seen.withLock { $0 }
        #expect(result == [packets[0], packets[2]])
    }

    @MainActor @Test func silentVideoSocketRequestsTheTailThenAKeyframeAndReportsOnlyUntilStop() async throws {
        let socket = FixtureSocket([
            #"{"type":"stream","action":"setstatus","value":{"codec":"h264","proto":5}}"#,
            #"{"type":"stream","action":"key","value":"00000000000000000000000000000000"}"#,
            #"{"type":"settings","action":"udpforward","ip":"127.0.0.1","audioport":9001,"videoport":9002}"#,
        ])
        let first = shard(65535, group: 31, count: 2)
        let transport = BoosteroidNativeTransport(socket: socket, mode: .fullHD, present: { _ in }, menu: {}, ready: {},
                                                  failure: { _ in Issue.record("Feedback should not fail the stream") }, controllers: { [] },
                                                  reportsEnabled: true, makeFlow: { _, port in LatencyFlow(packets: port == 9002 ? [first] : []) })
        let running = Task { try? await transport.run() }
        defer { transport.stop(); running.cancel() }
        try await waitUntil { socket.messages.contains { $0["action"] as? String == "bitrate" } }
        let messages = socket.messages
        let missing = messages.filter { $0["action"] as? String == "lostpackets" }
        #expect(missing.count == 1)
        #expect(missing.first?["value"] as? [Int] == [0])
        #expect(messages.filter { $0["action"] as? String == "lostkeyframe" }.count == 1)
        let report = try #require(messages.first { $0["action"] as? String == "bitrate" })
        #expect(report["receivedFrames"] as? Int == 1 && report["decodedFrames"] as? Int == 0)
        await transport.stop().value
        #expect(transport.reception == nil)
    }
}
