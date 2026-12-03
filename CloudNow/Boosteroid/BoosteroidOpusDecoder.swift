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

    func decode(_ packet: Data?) -> AVAudioPCMBuffer? {
        guard let output = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 960) else { return nil }
        guard let packet else {
            // A zero-length Opus frame requests PLC at the decoder. RFC 6716 section 3.2.1.
            return decode(Data([0xFC]))
        }
        guard let frames = Self.framesInPacket(packet), frames <= output.frameCapacity else { return nil }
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

    private static func framesInPacket(_ data: Data) -> UInt32? {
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
        return count > 0 ? UInt32(count * frames) : nil
    }
}
