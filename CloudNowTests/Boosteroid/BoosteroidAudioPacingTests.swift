import AVFAudio
@testable import CloudNow
import Foundation
import Testing

extension BoosteroidIntegrationTests {
    private func grouped(_ sequence: UInt8, _ copies: [(age: UInt8, toc: UInt8)]) -> Data {
        var packet = Data([1, UInt8(copies.count << 5) | 2, 0, 0, 0, sequence])
        for (age, toc) in copies {
            packet.append(contentsOf: [age, 0, 3, toc, 0xFF, 0xFE])
        }
        return packet
    }

    private func rtp(_ sequence: UInt16, _ timestamp: UInt32, _ toc: UInt8) -> Data {
        var packet = Data([0x80, 97])
        packet.append(contentsOf: withUnsafeBytes(of: sequence.bigEndian, Array.init))
        packet.append(contentsOf: withUnsafeBytes(of: timestamp.bigEndian, Array.init))
        packet.append(contentsOf: [0, 0, 0, 1, toc, 0xFF, 0xFE])
        return packet
    }

    @Test("Opus loss uses the primed packet duration", arguments: [(0xE4, 120), (0xEC, 240), (0xF4, 480), (0xFC, 960)])
    func shortOpusLoss(toc: Int, expected: Int) throws {
        let key = try BoosteroidMediaKey(hex: String(repeating: "00", count: 16))
        var receiver = BoosteroidAudioPackets()
        let decoder = try BoosteroidOpusDecoder()
        // Stereo silence produced by libopus in restricted low-delay mode at 48 kHz.
        let packet = Data([UInt8(toc), 0xFF, 0xFE])
        for index in 1 ... 3 {
            _ = try receiver.receive(grouped(UInt8(index), [(0, UInt8(toc))]), version: 5, key: key)
            _ = decoder.decode(packet)
        }
        let entries = try receiver.receive(grouped(5, [(0, UInt8(toc))]), version: 5, key: key)
        #expect(entries == [.conceal(UInt32(expected)), .packet(packet)])
        let loss = BoosteroidOpusDecoder.concealmentPackets(frames: UInt32(expected))
        let concealed = try #require(loss.first)
        #expect(loss.count == 1)
        #expect(decoder.decode(concealed)?.frameLength == UInt32(expected))
        #expect(decoder.decode(packet)?.frameLength == UInt32(expected))
        #expect(try receiver.receive(grouped(4, [(0, UInt8(toc))]), version: 5, key: key).isEmpty)
    }

    @Test func groupedRecoveryStopsConcealingBeyondSevenPreviousPositions() throws {
        let key = try BoosteroidMediaKey(hex: String(repeating: "00", count: 16))
        let copies: [(UInt8, UInt8)] = [(0, 0xFC), (2, 0xEC), (5, 0xF4), (1, 0xEC), (4, 0xF4), (3, 0xF4)]
        let available: [BoosteroidAudioPackets.Entry] = [0xF4, 0xF4, 0xF4, 0xEC, 0xEC, 0xFC].enumerated().map {
            .packet(Data([UInt8($0.element), 0xFF, 0xFE]), recovered: $0.offset < 5)
        }
        for sequence: UInt8 in [18, 19] {
            var receiver = BoosteroidAudioPackets()
            _ = try receiver.receive(grouped(10, [(0, 0xF4)]), version: 5, key: key)
            let entries = try receiver.receive(grouped(sequence, copies), version: 5, key: key)
            let expected = sequence == 18 ? [.conceal(480), .conceal(480)] + available : available
            #expect(entries == expected)
        }
    }

    @Test func groupedLossUsesRecoveredDurationAndTreatsCurrentLossSeparately() throws {
        let key = try BoosteroidMediaKey(hex: String(repeating: "00", count: 16))
        var receiver = BoosteroidAudioPackets()
        let initialLoss = try receiver.receive(grouped(0, [(1, 0xEC)]), version: 5, key: key)
        #expect(initialLoss == [.conceal(240)])
        _ = try receiver.receive(grouped(1, [(0, 0xFC)]), version: 5, key: key)
        let short = Data([0xE4, 0xFF, 0xFE])
        let recovered = try receiver.receive(grouped(4, [(2, 0xE4)]), version: 5, key: key)
        #expect(recovered == [.packet(short, recovered: true), .conceal(120), .conceal(120)])
        let largeLoss = try receiver.receive(grouped(9, [(1, 0xE4)]), version: 5, key: key)
        #expect(largeLoss == [.packet(short, recovered: true), .conceal(120)])
    }

    @Test func rtpLossUsesWrappingSampleClockAndRejectsImplausibleDurations() throws {
        let key = try BoosteroidMediaKey(hex: String(repeating: "00", count: 16))
        let packet = Data([0xFC, 0xFF, 0xFE])
        for gap: UInt32 in [0, 119, 120, 480, 960, 1080, 48000, UInt32.max] {
            var receiver = BoosteroidAudioPackets()
            let start = UInt32.max - 239
            _ = try receiver.receive(rtp(.max, start, 0xF4), version: 2, key: key)
            let entries = try receiver.receive(rtp(1, start &+ 480 &+ gap, 0xFC), version: 2, key: key)
            let expected: [BoosteroidAudioPackets.Entry] = [120, 480, 960].contains(gap) ? [.conceal(gap), .packet(packet)] : [.packet(packet)]
            #expect(entries == expected)
            #expect(try receiver.receive(rtp(0, start &+ 480, 0xF4), version: 2, key: key).isEmpty)
        }
        var receiver = BoosteroidAudioPackets()
        _ = try receiver.receive(rtp(1, 1000, 0xEC), version: 5, key: key)
        let mixed = try receiver.receive(rtp(4, 2440, 0xFC), version: 5, key: key)
        #expect(mixed == [.conceal(1200), .packet(packet)])
        let lengths = BoosteroidOpusDecoder.concealmentPackets(frames: 1200).compactMap(BoosteroidOpusDecoder.framesInPacket)
        #expect(lengths == [960, 240])
        #expect(BoosteroidOpusDecoder.concealmentPackets(frames: .max).isEmpty)
        #expect(BoosteroidOpusDecoder.concealmentPackets(frames: 121).isEmpty)
        #expect(try receiver.receive(rtp(8, 6280, 0xFC), version: 5, key: key) == [.packet(packet)])
    }

    @Test("Downstream latency stays outside the 200 ms render budget", arguments: [220, 260])
    func delayedOutputLatency(milliseconds: Int) {
        let playout = BoosteroidAudioPlayout()
        var completions: [Int: () -> Void] = [:]
        for tick in 0 ..< 50 {
            completions.removeValue(forKey: tick)?()
            let accepted = playout.schedule(960) { type, complete in
                #expect(type == .dataRendered)
                let delay = type == .dataRendered ? 1 : milliseconds / 20
                completions[tick + delay] = { complete(type) }
            }
            #expect(accepted)
        }
        completions[50]?()
        #expect(playout.snapshot.queuedFrames == 0)
        #expect(playout.snapshot.peakFrames == 960)
        #expect(playout.snapshot.overflows == 0)
    }

    @Test func routeChangeFencesLateRenderCompletionsAndRejectsRealBacklog() {
        let playout = BoosteroidAudioPlayout()
        var previous: (() -> Void)?
        let first = playout.schedule(960) { type, complete in
            previous = { complete(type) }
        }
        #expect(first)
        playout.reset()
        var current: (() -> Void)?
        let full = playout.schedule(9600) { type, complete in
            current = { complete(type) }
        }
        #expect(full)
        previous?()
        #expect(playout.snapshot.queuedFrames == 9600)
        let overflow = playout.schedule(120) { _, _ in Issue.record("Scheduled beyond render capacity") }
        #expect(!overflow && playout.snapshot.overflows == 1)
        current?()
        current?()
        #expect(playout.snapshot.queuedFrames == 0)
    }
}
