import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import LiveKitWebRTC
import os.log
import Synchronization
import VideoToolbox

private nonisolated let h265Log = Logger(subsystem: "com.owenselles.CloudNow2", category: "H265Decoder")

/// Zero-copy view of an Annex-B access unit plus the one-copy AVCC conversion used by VideoToolbox.
nonisolated enum H265AnnexBConverter {
    struct NALUnit: Equatable, Sendable {
        /// Payload range in the access unit, excluding the start code.
        let range: Range<Int>
        /// H.265 nal_unit_type: (first payload byte >> 1) & 0x3F.
        let type: UInt8
    }

    struct ParameterSets: Equatable, Sendable {
        let units: [NALUnit]
        /// Small owned snapshot used to detect actual VPS/SPS/PPS changes between keyframes.
        let signature: [Data]
    }

    private static let vpsType: UInt8 = 32
    private static let spsType: UInt8 = 33
    private static let ppsType: UInt8 = 34
    private static let irapTypes: ClosedRange<UInt8> = 16 ... 21

    static func containsIRAP(_ nalus: [NALUnit]) -> Bool {
        nalus.contains { irapTypes.contains($0.type) }
    }

    static func nalUnits(in data: Data) -> [NALUnit] {
        data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return [] }
            let bytes = baseAddress.assumingMemoryBound(to: UInt8.self)
            var units: [NALUnit] = []
            var payloadStart: Int?
            var index = 0

            while index + 2 < rawBuffer.count {
                let startCodeLength: Int? = if index + 3 < rawBuffer.count,
                                               bytes[index] == 0,
                                               bytes[index + 1] == 0,
                                               bytes[index + 2] == 0,
                                               bytes[index + 3] == 1
                {
                    4
                } else if bytes[index] == 0,
                          bytes[index + 1] == 0,
                          bytes[index + 2] == 1
                {
                    3
                } else {
                    nil
                }

                guard let startCodeLength else {
                    index += 1
                    continue
                }
                if let payloadStart, index > payloadStart {
                    units.append(
                        NALUnit(
                            range: payloadStart ..< index,
                            type: (bytes[payloadStart] >> 1) & 0x3F
                        )
                    )
                }
                payloadStart = index + startCodeLength
                index += startCodeLength
            }

            if let payloadStart, payloadStart < rawBuffer.count {
                units.append(
                    NALUnit(
                        range: payloadStart ..< rawBuffer.count,
                        type: (bytes[payloadStart] >> 1) & 0x3F
                    )
                )
            }
            return units
        }
    }

    static func parameterSets(in data: Data, nalus: [NALUnit]) -> ParameterSets? {
        let vps = nalus.filter { $0.type == vpsType }
        let sps = nalus.filter { $0.type == spsType }
        let pps = nalus.filter { $0.type == ppsType }
        let units = vps + sps + pps
        guard !vps.isEmpty, !sps.isEmpty, !pps.isEmpty else { return nil }
        return ParameterSets(
            units: units,
            signature: units.map { Data(data[$0.range]) }
        )
    }

    /// Writes length prefixes and payloads directly into CoreMedia-owned storage.
    ///
    /// Input pointers exist only inside `Data.withUnsafeBytes`; no input pointer escapes. The returned
    /// `CMBlockBuffer` owns its separate AVCC allocation, and `CMSampleBuffer` retains that block for
    /// the complete synchronous VideoToolbox decode call.
    static func makeAVCCBlockBuffer(data: Data, nalus: [NALUnit]) -> CMBlockBuffer? {
        guard let byteCount = avccByteCount(dataCount: data.count, nalus: nalus) else { return nil }
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteCount,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteCount,
            flags: kCMBlockBufferAssureMemoryNowFlag,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == noErr, let blockBuffer else { return nil }

        var contiguousLength = 0
        var totalLength = 0
        var dataPointer: UnsafeMutablePointer<CChar>?
        let pointerStatus = CMBlockBufferGetDataPointer(
            blockBuffer,
            atOffset: 0,
            lengthAtOffsetOut: &contiguousLength,
            totalLengthOut: &totalLength,
            dataPointerOut: &dataPointer
        )
        guard pointerStatus == noErr,
              contiguousLength >= byteCount,
              totalLength == byteCount,
              let dataPointer
        else { return nil }

        let destination = UnsafeMutableRawPointer(dataPointer)
        let wroteAllBytes = data.withUnsafeBytes { rawBuffer -> Bool in
            guard let source = rawBuffer.baseAddress else { return false }
            var destinationOffset = 0
            for nalu in nalus {
                var length = UInt32(nalu.range.count).bigEndian
                withUnsafeBytes(of: &length) { lengthBytes in
                    destination
                        .advanced(by: destinationOffset)
                        .copyMemory(from: lengthBytes.baseAddress!, byteCount: MemoryLayout<UInt32>.size)
                }
                destinationOffset += MemoryLayout<UInt32>.size
                destination
                    .advanced(by: destinationOffset)
                    .copyMemory(
                        from: source.advanced(by: nalu.range.lowerBound),
                        byteCount: nalu.range.count
                    )
                destinationOffset += nalu.range.count
            }
            return destinationOffset == byteCount
        }
        return wroteAllBytes ? blockBuffer : nil
    }

    private static func avccByteCount(dataCount: Int, nalus: [NALUnit]) -> Int? {
        guard !nalus.isEmpty else { return nil }
        var total = 0
        for nalu in nalus {
            guard nalu.range.lowerBound >= 0,
                  nalu.range.upperBound <= dataCount,
                  nalu.range.count <= Int(UInt32.max)
            else { return nil }
            let (unitLength, unitOverflow) = nalu.range.count.addingReportingOverflow(MemoryLayout<UInt32>.size)
            let (newTotal, totalOverflow) = total.addingReportingOverflow(unitLength)
            guard !unitOverflow, !totalOverflow else { return nil }
            total = newTotal
        }
        return total
    }
}

/// Tracks pixel-format candidates for a VideoToolbox H.265 format description until
/// the first frame decodes successfully.
///
/// VideoToolbox can accept an unsupported `kCVPixelBufferPixelFormatTypeKey` during
/// `VTDecompressionSessionCreate` and only reject it when the first frame decodes
/// (for example `kCVReturnInvalidPixelFormat`). Keeping the remaining candidates active
/// until the first decoded frame lets the decoder advance and retry on the next keyframe.
nonisolated struct H265PixelFormatFallback: Equatable, Sendable {
    private(set) var candidates: [OSType?] = [nil]
    private(set) var currentIndex = 0
    private(set) var hasConfirmedOutput = false
    private(set) var requiresKeyframe = false

    mutating func reset(candidates: [OSType?]) {
        self.candidates = candidates.isEmpty ? [nil] : candidates
        currentIndex = 0
        hasConfirmedOutput = false
        requiresKeyframe = false
    }

    var currentCandidate: OSType? {
        candidates[min(currentIndex, candidates.count - 1)]
    }

    mutating func select(index: Int) {
        currentIndex = min(max(0, index), candidates.count - 1)
    }

    mutating func consumePendingKeyframe() {
        requiresKeyframe = false
    }

    mutating func markFirstFrameDecoded() {
        hasConfirmedOutput = true
        requiresKeyframe = false
    }

    /// Advances to the next candidate if an output-format rejection occurs before the
    /// first decoded frame. Returns `true` when another candidate is available and the
    /// caller should tear down the session and retry from the next keyframe.
    mutating func advanceOnFormatRejection(
        decodeStatus: OSStatus,
        outputStatus: OSStatus?
    ) -> Bool {
        let rejected = Self.isOutputFormatRejection(decodeStatus)
            || (outputStatus.map(Self.isOutputFormatRejection) ?? false)
        guard !hasConfirmedOutput,
              rejected,
              currentIndex + 1 < candidates.count
        else {
            return false
        }
        currentIndex += 1
        requiresKeyframe = true
        return true
    }

    static func isOutputFormatRejection(_ status: OSStatus) -> Bool {
        switch status {
        case OSStatus(kCVReturnInvalidPixelFormat),
             OSStatus(kCVReturnPixelBufferNotMetalCompatible),
             kVTPixelTransferNotSupportedErr,
             kVTPixelTransferNotPermittedErr,
             kVTVideoDecoderUnsupportedDataFormatErr:
            true
        default:
            false
        }
    }
}

/// VideoToolbox H.265 decoder that preserves bit depth and colorimetry.
///
/// LiveKitWebRTC's built-in `LKRTCVideoDecoderH265` pins its VideoToolbox output to 8-bit
/// NV12 (`kCVPixelFormatType_420YpCbCr8BiPlanarFullRange`) and force-stamps BT.709/sRGB
/// color attachments on every frame, which crushes HEVC Main10 HDR10 streams to washed-out
/// 8-bit SDR. This decoder lets VideoToolbox emit its native output format (10-bit for
/// Main10) and propagate the bitstream's VUI colorimetry (PQ/BT.2020 for HDR10) untouched.
/// The upstream fix is proposed as webrtc-sdk/webrtc#267; once it ships in a LiveKitWebRTC
/// release this class can be deleted and `CloudVideoDecoderFactory` reverted to the default
/// decoder.
final nonisolated class CloudVideoDecoderH265: NSObject, LKRTCVideoDecoder, @unchecked Sendable {
    private let pixelFormatProvider: @Sendable (CMVideoFormatDescription) -> [OSType?]
    private var callback: RTCVideoDecoderCallback?
    private var videoFormat: CMVideoFormatDescription?
    private var parameterSetSignature: [Data]?
    private var session: VTDecompressionSession?
    private var pixelFormatFallback = H265PixelFormatFallback()

    init(
        pixelFormatProvider: @escaping @Sendable (CMVideoFormatDescription) -> [OSType?] =
            CloudVideoDecoderH265.preferredPixelFormats(for:)
    ) {
        self.pixelFormatProvider = pixelFormatProvider
        super.init()
    }

    func setCallback(_ callback: @escaping RTCVideoDecoderCallback) {
        self.callback = callback
    }

    func startDecode(withNumberOfCores _: Int32) -> NSInteger {
        0 // WEBRTC_VIDEO_CODEC_OK
    }

    func release() -> NSInteger {
        destroySession()
        videoFormat = nil
        parameterSetSignature = nil
        pixelFormatFallback.reset(candidates: [nil])
        callback = nil
        return 0
    }

    func implementationName() -> String {
        "GFNVideoToolboxH265"
    }

    func decode(
        _ encodedImage: LKRTCEncodedImage,
        missingFrames _: Bool,
        codecSpecificInfo _: (any LKRTCCodecSpecificInfo)?,
        renderTimeMs _: Int64
    ) -> NSInteger {
        let data = encodedImage.buffer
        guard !data.isEmpty else { return -1 }
        let nalus = H265AnnexBConverter.nalUnits(in: data)
        guard !nalus.isEmpty else { return -1 }

        // Keyframes carry VPS/SPS/PPS in-band (GFN requests sps-pps-idr-in-keyframe).
        // Rebuild the format description when parameter sets arrive and differ.
        if let parameterSets = H265AnnexBConverter.parameterSets(in: data, nalus: nalus),
           parameterSets.signature != parameterSetSignature
        {
            if let format = Self.makeFormatDescription(data: data, parameterSets: parameterSets) {
                parameterSetSignature = parameterSets.signature
                let formatChanged = videoFormat.map { !CMFormatDescriptionEqual($0, otherFormatDescription: format) } ?? true
                if formatChanged {
                    videoFormat = format
                    pixelFormatFallback.reset(candidates: pixelFormatProvider(format))
                    destroySession()
                }
            }
        }
        guard let videoFormat else {
            // No parameter sets seen yet (e.g. joined mid-stream) — request a keyframe.
            return -1
        }
        let awaitingKeyframe = pixelFormatFallback.requiresKeyframe
        if awaitingKeyframe {
            let isKeyframe = encodedImage.frameType == .videoFrameKey
                || H265AnnexBConverter.containsIRAP(nalus)
            guard isKeyframe else { return -1 }
        }
        if session == nil, !createSession(format: videoFormat) {
            return -1
        }
        guard let session, let sampleBuffer = Self.makeSampleBuffer(data: data, nalus: nalus, format: videoFormat) else {
            return -1
        }
        if awaitingKeyframe {
            pixelFormatFallback.consumePendingKeyframe()
        }

        let rtpTimestamp = Int32(bitPattern: encodedImage.timeStamp)
        let outputResult = Mutex<(decoded: Bool, errorStatus: OSStatus?)>((false, nil))
        let handler: VTDecompressionOutputHandler = { [weak self] status, _, imageBuffer, _, _ in
            guard status == noErr, let imageBuffer else {
                h265Log.error("decode output failed: \(status)")
                outputResult.withLock { result in
                    if result.errorStatus == nil {
                        result.errorStatus = status
                    }
                }
                return
            }
            outputResult.withLock { $0.decoded = true }
            let frame = LKRTCVideoFrame(
                buffer: LKRTCCVPixelBuffer(pixelBuffer: imageBuffer),
                rotation: ._0,
                timeStampNs: 0
            )
            frame.timeStamp = rtpTimestamp
            self?.callback?(frame)
        }
        // Synchronous decode: GFN streams have no B-frame reordering (zero-latency encode),
        // so decode order is display order and no reorder queue is needed.
        var status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil, outputHandler: handler)
        if status == kVTInvalidSessionErr {
            // Session dies when the app is backgrounded — recreate and retry once.
            destroySession()
            guard createSession(format: videoFormat), let retrySession = self.session else { return -1 }
            outputResult.withLock { $0 = (false, nil) }
            status = VTDecompressionSessionDecodeFrame(retrySession, sampleBuffer: sampleBuffer, flags: [], infoFlagsOut: nil, outputHandler: handler)
        }
        let result = outputResult.withLock { $0 }
        if status != noErr || result.errorStatus != nil {
            if pixelFormatFallback.advanceOnFormatRejection(
                decodeStatus: status,
                outputStatus: result.errorStatus
            ) {
                let nextLabel = pixelFormatFallback.currentCandidate.map(Self.fourCC) ?? "auto"
                let rejectedStatus = result.errorStatus ?? status
                h265Log.warning(
                    "pixel format rejected (\(rejectedStatus)); switching to \(nextLabel, privacy: .public) on next keyframe"
                )
                destroySession()
            } else {
                h265Log.error("decode failed: \(status)")
            }
            return -1
        }
        if result.decoded {
            pixelFormatFallback.markFirstFrameDecoded()
        }
        return 0
    }

    // MARK: - VideoToolbox session

    private func createSession(format: CMVideoFormatDescription) -> Bool {
        // Explicit uncompressed pixel formats for 4:4:4 streams avoid Apple Silicon
        // lossless-compressed IOSurface formats (e.g. '&xv4' for 10-bit 4:4:4 on A15/M2)
        // that can render black in AVSampleBufferDisplayLayer, while keeping VideoToolbox's
        // automatic (compressed) output for 4:2:0 streams where native '&xv0' renders cleanly.
        let candidates = pixelFormatFallback.candidates
        let startIndex = pixelFormatFallback.currentIndex
        var newSession: VTDecompressionSession?
        var chosenIndex = startIndex
        var lastStatus: OSStatus = noErr

        for index in startIndex ..< candidates.count {
            let pixelFormat = candidates[index]
            var attributes: [CFString: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                kCVPixelBufferMetalCompatibilityKey: true,
            ]
            if let pixelFormat {
                attributes[kCVPixelBufferPixelFormatTypeKey] = pixelFormat
            }
            let status = VTDecompressionSessionCreate(
                allocator: kCFAllocatorDefault,
                formatDescription: format,
                decoderSpecification: nil,
                imageBufferAttributes: attributes as CFDictionary,
                outputCallback: nil,
                decompressionSessionOut: &newSession
            )
            lastStatus = status
            if status == noErr, newSession != nil {
                chosenIndex = index
                break
            }
            newSession = nil
        }
        guard let newSession else {
            h265Log.error("VTDecompressionSessionCreate failed: \(lastStatus)")
            return false
        }
        pixelFormatFallback.select(index: chosenIndex)
        VTSessionSetProperty(newSession, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        let formatLabel = pixelFormatFallback.currentCandidate.map(Self.fourCC) ?? "auto"
        h265Log.info("VTDecompressionSession created (requestedPixelFormat=\(formatLabel, privacy: .public))")
        session = newSession
        return true
    }

    private func destroySession() {
        if let session {
            VTDecompressionSessionWaitForAsynchronousFrames(session)
            VTDecompressionSessionInvalidate(session)
        }
        session = nil
    }

    static func preferredPixelFormats(for format: CMVideoFormatDescription) -> [OSType?] {
        guard let atoms = CMFormatDescriptionGetExtension(
            format,
            extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
        ) as? [String: Any],
            let hvcc = atoms["hvcC"] as? Data,
            hvcc.count >= 19
        else {
            return [nil]
        }

        // ISO/IEC 14496-15 HEVCDecoderConfigurationRecord:
        // byte 16 low 2 bits = chroma_format_idc (3 == 4:4:4),
        // byte 17 low 3 bits = bit_depth_luma_minus8 (2 == 10-bit).
        let chromaFormatIdc = hvcc[hvcc.startIndex + 16] & 0x03
        guard chromaFormatIdc == 3 else {
            // Keep VideoToolbox automatic selection for 4:2:0 so Apple Silicon can retain
            // smaller native lossless-compressed surfaces (e.g. '&xv0').
            return [nil]
        }

        let bitDepthLumaMinus8 = hvcc[hvcc.startIndex + 17] & 0x07
        let isTenBit = bitDepthLumaMinus8 >= 2
        let fullRange = (CMFormatDescriptionGetExtension(
            format,
            extensionKey: kCMFormatDescriptionExtension_FullRangeVideo
        ) as? Bool) ?? false

        switch (isTenBit, fullRange) {
        case (true, true):
            return [
                kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
                kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                nil,
            ]
        case (true, false):
            return [
                kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                nil,
            ]
        case (false, true):
            return [
                kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                nil,
            ]
        case (false, false):
            return [
                kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                nil,
            ]
        }
    }

    private static func fourCC(_ value: OSType) -> String {
        let scalars = [
            UnicodeScalar((value >> 24) & 0xFF),
            UnicodeScalar((value >> 16) & 0xFF),
            UnicodeScalar((value >> 8) & 0xFF),
            UnicodeScalar(value & 0xFF),
        ]
        let text = scalars.compactMap { $0 }.map(Character.init)
        return text.count == 4 ? String(text) : "\(value)"
    }

    // MARK: - VideoToolbox buffers

    private static func makeFormatDescription(
        data: Data,
        parameterSets: H265AnnexBConverter.ParameterSets
    ) -> CMVideoFormatDescription? {
        var format: CMVideoFormatDescription?
        let status = data.withUnsafeBytes { rawBuffer -> OSStatus in
            guard let baseAddress = rawBuffer.baseAddress else {
                return kCMFormatDescriptionError_InvalidParameter
            }
            var pointers = parameterSets.units.map {
                baseAddress
                    .advanced(by: $0.range.lowerBound)
                    .assumingMemoryBound(to: UInt8.self)
            }
            var sizes = parameterSets.units.map(\.range.count)
            // CoreMedia consumes/copies these parameter sets synchronously. None of the pointers
            // are stored by CloudNow or allowed to outlive this `withUnsafeBytes` scope.
            return CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                allocator: kCFAllocatorDefault,
                parameterSetCount: parameterSets.units.count,
                parameterSetPointers: &pointers,
                parameterSetSizes: &sizes,
                nalUnitHeaderLength: 4,
                extensions: nil,
                formatDescriptionOut: &format
            )
        }
        guard status == noErr else {
            h265Log.error("format description creation failed: \(status)")
            return nil
        }
        return format
    }

    /// Converts the Annex-B access unit to a 4-byte-length-prefixed sample buffer.
    private static func makeSampleBuffer(
        data: Data,
        nalus: [H265AnnexBConverter.NALUnit],
        format: CMVideoFormatDescription
    ) -> CMSampleBuffer? {
        guard let blockBuffer = H265AnnexBConverter.makeAVCCBlockBuffer(data: data, nalus: nalus) else {
            return nil
        }
        var sampleBuffer: CMSampleBuffer?
        let status = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: format,
            sampleCount: 1,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr else { return nil }
        return sampleBuffer
    }
}

/// Source compatibility for existing native-provider references.
typealias GFNVideoDecoderH265 = CloudVideoDecoderH265
