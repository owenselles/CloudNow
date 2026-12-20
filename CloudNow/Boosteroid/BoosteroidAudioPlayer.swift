import AudioToolbox
import AVFAudio
import Foundation
import os
import Synchronization

@MainActor
final class BoosteroidAudioPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let decoder: BoosteroidOpusDecoder
    private var receiver = BoosteroidAudioPackets()
    private let playout = BoosteroidAudioPlayout()
    private let log = Logger(subsystem: "com.owenselles.CloudNow2", category: "BoosteroidAudio")
    private var recoveredPackets = 0
    private var rejectedPackets = 0
    private var concealedFrames = 0
    private var packetFrames: UInt32 = 0
    private var peakHandoffMS = 0.0
    private var stopped = false
    private(set) var decodedAudioRate: Double?
    private var routeObserver: NSObjectProtocol?

    init(routeFailure: @escaping @MainActor () -> Void) throws {
        decoder = try BoosteroidOpusDecoder()
        try CloudAudioSessionCoordinator().activatePlayback()
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: decoder.pcm)
        try engine.start()
        node.play()
        routeObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.stopped else { return }
                do { try self.restart() } catch { routeFailure() }
            }
        }
    }

    func receive(_ packet: Data, version: Int, key: BoosteroidMediaKey, arrival: ContinuousClock.Instant) {
        guard !stopped else { return }
        peakHandoffMS = max(peakHandoffMS, arrival.duration(to: .now) / .milliseconds(1))
        guard let entries = try? receiver.receive(packet, version: version, key: key), !entries.isEmpty else {
            rejectedPackets += 1
            return
        }
        for entry in entries {
            switch entry {
            case let .packet(data, recovered):
                schedule(data, recovered: recovered, concealed: false)
            case let .conceal(frames):
                for packet in BoosteroidOpusDecoder.concealmentPackets(frames: frames) {
                    schedule(packet, recovered: false, concealed: true)
                }
            }
        }
    }

    private func schedule(_ packet: Data, recovered: Bool, concealed: Bool) {
        guard let decoded = decoder.decode(packet) else {
            rejectedPackets += 1
            return
        }
        decodedAudioRate = decoded.format.sampleRate
        if !concealed {
            packetFrames = BoosteroidOpusDecoder.framesInPacket(packet) ?? 0
        }
        guard playout.schedule(decoded.frameLength, enqueue: { type, completion in
            node.scheduleBuffer(decoded, completionCallbackType: type, completionHandler: completion)
        }) else { return }
        if recovered {
            recoveredPackets += 1
        }
        if concealed {
            concealedFrames += Int(decoded.frameLength)
        }
    }

    func logDiagnostics() {
        let buffers = playout.snapshot
        let outputMS = node.outputPresentationLatency * 1000
        let packets = "Opus frames=\(packetFrames) recovered=\(recoveredPackets) PLC frames=\(concealedFrames) rejected=\(rejectedPackets) overflow=\(buffers.overflows)"
        let timing = "Audio queue frames=\(buffers.queuedFrames) peak=\(buffers.peakFrames) render ms=\(buffers.renderMS) output ms=\(outputMS) peak handoff ms=\(peakHandoffMS)"
        log.debug("\(packets, privacy: .public) \(timing, privacy: .public)")
        peakHandoffMS = 0
    }

    private func restart() throws {
        playout.reset()
        node.stop()
        decoder.reset()
        try engine.start()
        node.play()
    }

    func stop() {
        if let routeObserver {
            NotificationCenter.default.removeObserver(routeObserver)
        }
        routeObserver = nil
        stopped = true
        node.stop()
        engine.stop()
        playout.reset()
        decoder.reset()
    }
}

/// Count outstanding PCM until the player renders it. Device latency and
/// delayed main-actor work must not consume the 200 ms render queue budget.
final nonisolated class BoosteroidAudioPlayout: Sendable {
    private let buffers = Mutex(BoosteroidAudioBuffers())
    var snapshot: BoosteroidAudioBuffers {
        buffers.withLock { $0 }
    }

    func schedule(_ length: AVAudioFrameCount, enqueue: (AVAudioPlayerNodeCompletionCallbackType, @escaping @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void) -> Void) -> Bool {
        guard let receipt = buffers.withLock({ $0.schedule(length) }) else { return false }
        let start = ContinuousClock.now
        enqueue(.dataRendered) { [weak self] _ in
            let elapsed = start.duration(to: .now) / .milliseconds(1)
            self?.buffers.withLock { $0.complete(receipt, renderMS: elapsed) }
        }
        return true
    }

    func reset() {
        buffers.withLock { $0.reset() }
    }
}

/// Receipts survive a route change so a late or repeated completion cannot debit a new buffer.
nonisolated struct BoosteroidAudioBuffers {
    private(set) var overflows = 0
    private(set) var peakFrames: AVAudioFrameCount = 0
    private(set) var renderMS = 0.0
    private var next: UInt64 = 0
    private var lengths: [UInt64: AVAudioFrameCount] = [:]
    private(set) var queuedFrames: AVAudioFrameCount = 0

    mutating func schedule(_ length: AVAudioFrameCount) -> UInt64? {
        guard length > 0 else { return nil }
        guard length <= 9600 - queuedFrames else {
            overflows += 1
            return nil
        }
        next &+= 1
        lengths[next] = length
        queuedFrames += length
        peakFrames = max(peakFrames, queuedFrames)
        return next
    }

    mutating func complete(_ receipt: UInt64, renderMS: Double = 0) {
        if let length = lengths.removeValue(forKey: receipt) {
            queuedFrames -= length
            self.renderMS = renderMS
        }
    }

    mutating func reset() {
        lengths.removeAll(keepingCapacity: true)
        queuedFrames = 0
        peakFrames = 0
        renderMS = 0
    }
}
