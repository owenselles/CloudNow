import AudioToolbox
import AVFAudio
import Foundation

/// A single serial audio receiver owns this stateful 48 kHz stereo decoder.
final nonisolated class BoosteroidOpusDecoder {
    let pcm: AVAudioFormat
    private let opus: AVAudioFormat
    private let converter: AVAudioConverter

    init() throws {
        var format = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0,
                                                 mBytesPerPacket: 0, mFramesPerPacket: 0, mBytesPerFrame: 0,
                                                 mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
        guard let opus = AVAudioFormat(streamDescription: &format),
              let pcm = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2),
              let converter = AVAudioConverter(from: opus, to: pcm) else { throw BoosteroidError.invalidResponse }
        self.opus = opus
        self.pcm = pcm
        self.converter = converter
        converter.primeMethod = .none
    }

    /// Zero-byte Opus frames request concealment. Split mixed-duration gaps into
    /// exact 2.5, 5, 10 or 20 ms frames without rounding up to the decoder capacity.
    static func concealmentPackets(frames: UInt32) -> [Data] {
        guard frames <= 1920, frames.isMultiple(of: 120) else { return [] }
        var remaining = frames
        var packets: [Data] = []
        let sizes: [(UInt32, UInt8)] = [(960, 0xFC), (480, 0xF4), (240, 0xEC), (120, 0xE4)]
        for (size, toc) in sizes {
            while remaining >= size {
                packets.append(Data([toc]))
                remaining -= size
            }
        }
        return packets
    }

    func decode(_ packet: Data) -> AVAudioPCMBuffer? {
        guard let frames = Self.framesInPacket(packet),
              let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 960) else { return nil }
        let input = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: packet.count)
        packet.copyBytes(to: input.data.assumingMemoryBound(to: UInt8.self), count: packet.count)
        input.byteLength = UInt32(packet.count)
        input.packetCount = 1
        input.packetDescriptions?.pointee = .init(mStartOffset: 0, mVariableFramesInPacket: frames, mDataByteSize: UInt32(packet.count))
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, result in
            if supplied {
                result.pointee = .noDataNow; return nil
            }
            supplied = true
            result.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0, output.frameLength <= frames else { return nil }
        return output
    }

    func reset() {
        converter.reset()
    }

    static func framesInPacket(_ data: Data) -> UInt32? {
        guard let toc = data.first, data.count <= 1275 else { return nil }
        let size = Int((toc >> 3) & 3)
        let frames: Int = if toc & 0x80 != 0 {
            120 << size
        } else if toc & 0x60 == 0x60 {
            toc & 8 == 0 ? 480 : 960
        } else {
            size == 3 ? 2880 : 480 << size
        }
        let count: Int
        switch toc & 3 {
        case 0: count = 1
        case 1, 2: count = 2
        default:
            guard let next = data.dropFirst().first else { return nil }
            count = Int(next & 63)
        }
        let total = count * frames
        return (120 ... 960).contains(total) ? UInt32(total) : nil
    }
}
