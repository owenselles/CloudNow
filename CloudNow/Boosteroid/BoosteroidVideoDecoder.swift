import CoreMedia
import Foundation
import Synchronization
import VideoToolbox

nonisolated enum BoosteroidVideoCodec: String, Sendable {
    case avc = "h264"
    case hevc = "h265"
}

actor BoosteroidVideoDecoder {
    typealias SubmitFrame = @Sendable (VTDecompressionSession, CMSampleBuffer, @escaping VTDecompressionOutputHandler) -> OSStatus
    private let submitFrame: SubmitFrame
    private let codec: BoosteroidVideoCodec
    private let requireHardware: Bool
    private var format: CMFormatDescription?
    private var session: VTDecompressionSession?
    private var parameters: [Int: Data] = [:]
    private var formatParameters: [Data] = []
    private var receiver = BoosteroidVideoPackets()
    private var waitingForKeyframe = true
    private let present: @Sendable (CVPixelBuffer) -> Void

    private static func submitSynchronously(_ session: VTDecompressionSession, _ sample: CMSampleBuffer, _ output: @escaping VTDecompressionOutputHandler) -> OSStatus {
        VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [], infoFlagsOut: nil, outputHandler: output)
    }

    init(codec: BoosteroidVideoCodec, requireHardware: Bool = false, submitFrame: @escaping SubmitFrame = BoosteroidVideoDecoder.submitSynchronously,
         present: @escaping @Sendable (CVPixelBuffer) -> Void)
    {
        self.submitFrame = submitFrame
        self.requireHardware = requireHardware
        self.codec = codec
        self.present = present
    }

    struct Feedback: Sendable {
        let repair: (sequences: [UInt16], deadline: ContinuousClock.Instant)?
        let needsKeyframe: Bool
        let report: BoosteroidReception.Report?
    }

    private var rtt = BoosteroidStreamRTT()

    func updateRTT(_ estimate: BoosteroidStreamRTT) {
        rtt = estimate
    }

    func feedback(at now: ContinuousClock.Instant = .now) -> Feedback? {
        let repair = receiver.repair(at: now, rtt: rtt.estimate(at: now))
        let needsKeyframe = receiver.takeKeyframeRequest()
        if needsKeyframe {
            waitingForKeyframe = true
        }
        let report = receiver.reception.sample(at: now)
        guard repair != nil || needsKeyframe || report != nil else { return nil }
        return Feedback(repair: repair, needsKeyframe: needsKeyframe, report: report)
    }

    /// True requests an intra frame on the control channel.
    func receive(_ packet: Data, key: BoosteroidMediaKey, arrival: ContinuousClock.Instant = .now) -> Bool {
        defer { receiver.reception.peakProcessing = max(receiver.reception.peakProcessing, .now - arrival) }
        do {
            let units = try receiver.receive(packet, key: key, now: arrival)
            let missingFrame = receiver.takeKeyframeRequest()
            if missingFrame {
                waitingForKeyframe = true
            }
            for unit in units {
                try decode(unit)
            }
            return waitingForKeyframe && (missingFrame || !units.isEmpty)
        } catch {
            waitingForKeyframe = true
            return true
        }
    }

    func decode(_ unit: Data) throws {
        let nalus = H265AnnexBConverter.nalUnits(in: unit)
        let required = codec == .avc ? [7, 8] : [32, 33, 34]
        var isKeyframe = false
        var hasPicture = false
        for nalu in nalus {
            let type = codec == .avc ? Int(unit[nalu.range.lowerBound] & 31) : Int(nalu.type)
            if required.contains(type) {
                parameters[type] = unit.subdata(in: nalu.range)
            }
            if codec == .avc {
                isKeyframe = isKeyframe || type == 5
                hasPicture = hasPicture || (1 ... 5).contains(type)
            } else {
                isKeyframe = isKeyframe || (16 ... 21).contains(type)
                hasPicture = hasPicture || type < 32
            }
        }
        guard hasPicture else { return }
        let ordered = required.compactMap { parameters[$0] }
        guard ordered.count == required.count else { throw BoosteroidError.invalidResponse }
        if ordered != formatParameters || session == nil {
            stop()
            let format = try codec == .avc ? CMFormatDescription(h264ParameterSets: ordered) : CMFormatDescription(hevcParameterSets: ordered)
            let dimensions = CMVideoFormatDescriptionGetDimensions(format)
            let specification: CFDictionary? = requireHardware ? [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary : nil
            guard dimensions.width > 0, dimensions.height > 0, dimensions.width <= 4096, dimensions.height <= 2304,
                  VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: specification,
                                               imageBufferAttributes: nil, outputCallback: nil, decompressionSessionOut: &session) == noErr,
                  let session else { throw BoosteroidError.invalidResponse }
            VTSessionSetProperty(session, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
            self.format = format
            formatParameters = ordered
        }
        if waitingForKeyframe, !isKeyframe {
            return
        }
        guard let session, let format, let sample = CloudVideoDecoderH265.makeSampleBuffer(data: unit, nalus: nalus, format: format) else {
            throw BoosteroidError.invalidResponse
        }
        // With synchronous decode flags, the output callback completes before DecodeFrame returns.
        let outputStatus = Mutex((status: noErr, decoded: false))
        let status = submitFrame(session, sample) { [present] status, _, buffer, _, _ in
            outputStatus.withLock { $0 = (status, status == noErr && buffer != nil) }
            if status == noErr, let buffer {
                present(buffer)
            }
        }
        let result = outputStatus.withLock { $0 }
        guard status == noErr, result.status == noErr else {
            waitingForKeyframe = true
            throw BoosteroidError.invalidResponse
        }
        if result.decoded {
            receiver.reception.decoded += 1
        }
        waitingForKeyframe = false
    }

    func stop() {
        if let session {
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
        format = nil
        waitingForKeyframe = true
    }
}
