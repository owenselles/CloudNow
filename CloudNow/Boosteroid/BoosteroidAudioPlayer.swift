import AudioToolbox
import AVFAudio
import Foundation

@MainActor
final class BoosteroidAudioPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let decoder: BoosteroidOpusDecoder
    private var receiver = BoosteroidAudioPackets()
    private var buffers = BoosteroidAudioBuffers()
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

    func receive(_ packet: Data, version: Int, key: BoosteroidMediaKey) {
        guard let entries = try? receiver.receive(packet, version: version, key: key) else { return }
        for entry in entries {
            guard let decoded = decoder.decode(entry) else { continue }
            decodedAudioRate = decoded.format.sampleRate
            guard let receipt = buffers.schedule(decoded.frameLength) else { continue }
            node.scheduleBuffer(decoded, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor in
                    self?.buffers.complete(receipt)
                }
            }
        }
    }

    private func restart() throws {
        buffers.reset()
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
        buffers.reset()
        decoder.reset()
    }
}

/// Receipts survive a route change so a late or repeated completion cannot debit a new buffer.
nonisolated struct BoosteroidAudioBuffers {
    private var next: UInt64 = 0
    private var lengths: [UInt64: AVAudioFrameCount] = [:]
    private(set) var queuedFrames: AVAudioFrameCount = 0

    mutating func schedule(_ length: AVAudioFrameCount) -> UInt64? {
        guard length > 0, length <= 9600 - queuedFrames else { return nil }
        next &+= 1
        lengths[next] = length
        queuedFrames += length
        return next
    }

    mutating func complete(_ receipt: UInt64) {
        if let length = lengths.removeValue(forKey: receipt) {
            queuedFrames -= length
        }
    }

    mutating func reset() {
        lengths.removeAll(keepingCapacity: true)
        queuedFrames = 0
    }
}
