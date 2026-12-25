@testable import CloudNow
import CoreMedia
import CoreVideo
import Foundation
@preconcurrency import LiveKitWebRTC
import Synchronization
import Testing
import VideoToolbox

struct H265AnnexBConverterTests {
    @Test("Annex-B parser recognizes mixed start-code lengths without copying payloads")
    func parsesMixedStartCodes() {
        let data = Data([
            0, 0, 0, 1, 0x40, 0x01, 0xAA,
            0, 0, 1, 0x42, 0x01, 0xBB,
            0, 0, 0, 1, 0x44, 0x01, 0xCC, 0xDD,
        ])

        let units = H265AnnexBConverter.nalUnits(in: data)

        #expect(units == [
            .init(range: 4 ..< 7, type: 32),
            .init(range: 10 ..< 13, type: 33),
            .init(range: 17 ..< 21, type: 34),
        ])
    }

    @Test("AVCC output has one big-endian length prefix per NAL unit")
    func createsExpectedAVCCBytes() throws {
        let data = Data([
            0, 0, 0, 1, 0x40, 0x01, 0xAA,
            0, 0, 1, 0x42, 0x01, 0xBB,
            0, 0, 0, 1, 0x44, 0x01, 0xCC, 0xDD,
        ])
        let units = H265AnnexBConverter.nalUnits(in: data)
        let blockBuffer = try #require(H265AnnexBConverter.makeAVCCBlockBuffer(data: data, nalus: units))

        #expect(try bytes(in: blockBuffer) == Data([
            0, 0, 0, 3, 0x40, 0x01, 0xAA,
            0, 0, 0, 3, 0x42, 0x01, 0xBB,
            0, 0, 0, 4, 0x44, 0x01, 0xCC, 0xDD,
        ]))
    }

    @Test(
        "Malformed access units yield no NAL units",
        arguments: [
            Data(),
            Data([0x40, 0x01, 0xAA]),
            Data([0, 0, 1]),
            Data([0, 0, 0, 1]),
        ]
    )
    func rejectsMalformedAccessUnits(_ data: Data) {
        #expect(H265AnnexBConverter.nalUnits(in: data).isEmpty)
    }

    @Test("Only VPS, SPS, or PPS payload changes alter the parameter-set signature")
    func detectsParameterSetChanges() throws {
        let baseline = Data([
            0, 0, 1, 0x40, 0x01, 0xAA,
            0, 0, 1, 0x42, 0x01, 0xBB,
            0, 0, 1, 0x44, 0x01, 0xCC,
            0, 0, 1, 0x26, 0x01, 0xDD,
        ])
        let differentFrame = Data([
            0, 0, 1, 0x40, 0x01, 0xAA,
            0, 0, 1, 0x42, 0x01, 0xBB,
            0, 0, 1, 0x44, 0x01, 0xCC,
            0, 0, 1, 0x26, 0x01, 0xEE,
        ])
        let changedPPS = Data([
            0, 0, 1, 0x40, 0x01, 0xAA,
            0, 0, 1, 0x42, 0x01, 0xBB,
            0, 0, 1, 0x44, 0x01, 0xCD,
            0, 0, 1, 0x26, 0x01, 0xDD,
        ])

        let baselineSets = try #require(parameterSets(in: baseline))
        let differentFrameSets = try #require(parameterSets(in: differentFrame))
        let changedSets = try #require(parameterSets(in: changedPPS))

        #expect(baselineSets.signature == differentFrameSets.signature)
        #expect(baselineSets.signature != changedSets.signature)
    }

    @Test("CoreMedia owns AVCC bytes after the input Data lifetime ends")
    func blockBufferOwnsConvertedBytes() throws {
        let expected = Data([0, 0, 0, 3, 0x26, 0x01, 0xAB])
        let blockBuffer: CMBlockBuffer = try {
            var source = Data([0, 0, 1, 0x26, 0x01, 0xAB])
            let units = H265AnnexBConverter.nalUnits(in: source)
            let block = try #require(H265AnnexBConverter.makeAVCCBlockBuffer(data: source, nalus: units))
            source.resetBytes(in: source.startIndex ..< source.endIndex)
            return block
        }()

        #expect(try bytes(in: blockBuffer) == expected)
    }

    private func parameterSets(in data: Data) -> H265AnnexBConverter.ParameterSets? {
        H265AnnexBConverter.parameterSets(
            in: data,
            nalus: H265AnnexBConverter.nalUnits(in: data)
        )
    }

    private func bytes(in blockBuffer: CMBlockBuffer) throws -> Data {
        let length = CMBlockBufferGetDataLength(blockBuffer)
        var result = Data(count: length)
        let status = result.withUnsafeMutableBytes { destination in
            guard let baseAddress = destination.baseAddress else {
                return OSStatus(kCMBlockBufferBadPointerParameterErr)
            }
            return CMBlockBufferCopyDataBytes(
                blockBuffer,
                atOffset: 0,
                dataLength: length,
                destination: baseAddress
            )
        }
        try #require(status == noErr)
        return result
    }
}

struct CloudVideoDecoderH265PixelFormatTests {
    struct PixelFormatSelectionCase: Sendable {
        let chromaFormatIdc: UInt8
        let bitDepthLumaMinus8: UInt8
        let fullRange: Bool
        let expected: [OSType?]
    }

    @Test(
        "hvcC chroma, bit depth, and range select uncompressed pixel format candidates",
        arguments: [
            PixelFormatSelectionCase(
                chromaFormatIdc: 3,
                bitDepthLumaMinus8: 2,
                fullRange: false,
                expected: [
                    kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
                    kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                    nil,
                ]
            ),
            PixelFormatSelectionCase(
                chromaFormatIdc: 3,
                bitDepthLumaMinus8: 2,
                fullRange: true,
                expected: [
                    kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
                    kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
                    nil,
                ]
            ),
            PixelFormatSelectionCase(
                chromaFormatIdc: 3,
                bitDepthLumaMinus8: 0,
                fullRange: false,
                expected: [
                    kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
                    kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    nil,
                ]
            ),
            PixelFormatSelectionCase(
                chromaFormatIdc: 3,
                bitDepthLumaMinus8: 0,
                fullRange: true,
                expected: [
                    kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
                    kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                    nil,
                ]
            ),
            PixelFormatSelectionCase(
                chromaFormatIdc: 1,
                bitDepthLumaMinus8: 2,
                fullRange: false,
                expected: [nil]
            ),
            PixelFormatSelectionCase(
                chromaFormatIdc: 1,
                bitDepthLumaMinus8: 2,
                fullRange: true,
                expected: [nil]
            ),
            PixelFormatSelectionCase(
                chromaFormatIdc: 1,
                bitDepthLumaMinus8: 0,
                fullRange: false,
                expected: [nil]
            ),
            PixelFormatSelectionCase(
                chromaFormatIdc: 1,
                bitDepthLumaMinus8: 0,
                fullRange: true,
                expected: [nil]
            ),
        ]
    )
    func selectsUncompressedCandidatesFromHVCC(testCase: PixelFormatSelectionCase) throws {
        var hvcc = Data(repeating: 0, count: 23)
        hvcc[0] = 1 // configurationVersion
        hvcc[16] = 0xFC | (testCase.chromaFormatIdc & 0x03)
        hvcc[17] = 0xF8 | (testCase.bitDepthLumaMinus8 & 0x07)
        hvcc[18] = 0xF8 | (testCase.bitDepthLumaMinus8 & 0x07)

        let format = try makeHEVCFormatDescription(extensions: [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: ["hvcC": hvcc],
            kCMFormatDescriptionExtension_FullRangeVideo: testCase.fullRange,
        ])

        #expect(CloudVideoDecoderH265.preferredPixelFormats(for: format) == testCase.expected)
    }

    @Test("Keeps automatic selection when hvcC atom is absent or truncated")
    func keepsAutomaticSelectionWithoutHVCC() throws {
        let tenBitWithoutHVCC = try makeHEVCFormatDescription(extensions: [
            kCMFormatDescriptionExtension_BitsPerComponent: 10,
        ])
        let truncatedHVCC = try makeHEVCFormatDescription(extensions: [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: [
                "hvcC": Data(repeating: 0xFF, count: 18),
            ],
        ])
        let noExtensions = try makeHEVCFormatDescription(extensions: nil)

        #expect(CloudVideoDecoderH265.preferredPixelFormats(for: tenBitWithoutHVCC) == [nil])
        #expect(CloudVideoDecoderH265.preferredPixelFormats(for: truncatedHVCC) == [nil])
        #expect(CloudVideoDecoderH265.preferredPixelFormats(for: noExtensions) == [nil])
    }

    @Test("IRAP detection distinguishes HEVC keyframes from inter frames and parameter sets")
    func detectsIRAPNALUnits() {
        let idrFrame = H265AnnexBConverter.nalUnits(in: Data([
            0, 0, 1, 0x40, 0x01, 0xAA, // VPS (32)
            0, 0, 1, 0x42, 0x01, 0xBB, // SPS (33)
            0, 0, 1, 0x44, 0x01, 0xCC, // PPS (34)
            0, 0, 1, 0x26, 0x01, 0xDD, // IDR_W_RADL (19)
        ]))
        let craFrame = H265AnnexBConverter.nalUnits(in: Data([
            0, 0, 1, 0x2A, 0x01, 0xDD, // CRA_NUT (21)
        ]))
        let interFrame = H265AnnexBConverter.nalUnits(in: Data([
            0, 0, 1, 0x02, 0x01, 0xEE, // TRAIL_R (1)
        ]))

        #expect(H265AnnexBConverter.containsIRAP(idrFrame))
        #expect(H265AnnexBConverter.containsIRAP(craFrame))
        #expect(!H265AnnexBConverter.containsIRAP(interFrame))
    }

    @Test("Fallback advances through remaining candidates on first-frame output format rejection")
    func advancesCandidatesOnFirstFrameFormatRejection() {
        var fallback = H265PixelFormatFallback()
        fallback.reset(candidates: [
            kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            nil,
        ])

        #expect(fallback.currentCandidate == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)
        #expect(!fallback.requiresKeyframe)

        // Session creation accepted candidate 0, then output callback returned kCVReturnInvalidPixelFormat.
        let advancedTo420 = fallback.advanceOnFormatRejection(
            decodeStatus: noErr,
            outputStatus: OSStatus(kCVReturnInvalidPixelFormat)
        )
        #expect(advancedTo420)
        #expect(fallback.currentCandidate == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange)
        #expect(fallback.requiresKeyframe)

        // Next keyframe clears the pending keyframe gate.
        fallback.consumePendingKeyframe()
        #expect(!fallback.requiresKeyframe)

        // If candidate 1 is also rejected, advance to automatic (nil).
        let advancedToAuto = fallback.advanceOnFormatRejection(
            decodeStatus: kVTPixelTransferNotSupportedErr,
            outputStatus: nil
        )
        #expect(advancedToAuto)
        #expect(fallback.currentCandidate == nil)
        #expect(fallback.requiresKeyframe)

        // No further candidates remain after auto (nil).
        let advancedPastEnd = fallback.advanceOnFormatRejection(
            decodeStatus: noErr,
            outputStatus: OSStatus(kCVReturnInvalidPixelFormat)
        )
        #expect(!advancedPastEnd)
        #expect(fallback.currentCandidate == nil)
    }

    @Test("Fallback ignores non-format decode errors and locks in after first decoded frame")
    func preservesCandidateOnNonFormatErrorAndAfterFirstDecode() {
        var fallback = H265PixelFormatFallback()
        fallback.reset(candidates: [
            kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
            nil,
        ])

        // Transient corrupt frame does not advance pixel format.
        let advancedOnCorrupt = fallback.advanceOnFormatRejection(
            decodeStatus: kVTVideoDecoderBadDataErr,
            outputStatus: kVTVideoDecoderBadDataErr
        )
        #expect(!advancedOnCorrupt)
        #expect(fallback.currentCandidate == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)

        // Once the first frame decodes, later errors do not downgrade the confirmed candidate.
        fallback.markFirstFrameDecoded()
        let advancedAfterDecode = fallback.advanceOnFormatRejection(
            decodeStatus: noErr,
            outputStatus: OSStatus(kCVReturnInvalidPixelFormat)
        )
        #expect(!advancedAfterDecode)
        #expect(fallback.currentCandidate == kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange)

        // Resetting for a new format description restores candidate 0 and clears confirmation.
        fallback.reset(candidates: [
            kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
            nil,
        ])
        #expect(!fallback.hasConfirmedOutput)
        #expect(!fallback.requiresKeyframe)
        #expect(fallback.currentCandidate == kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange)
    }

    @Test("Decoder recovers on next keyframe after VideoToolbox rejects an unsupported output pixel format")
    func recoversOnNextKeyframeAfterOutputFormatRejection() throws {
        let keyframeAnnexB = try encodeSingleHEVCKeyframe(width: 64, height: 64)
        let decoder = CloudVideoDecoderH265(pixelFormatProvider: { _ in
            // 1-bit monochrome is accepted by VTDecompressionSessionCreate on Apple VideoToolbox
            // and rejected with kCVReturnInvalidPixelFormat on first-frame output.
            [kCVPixelFormatType_1Monochrome, nil]
        })
        defer { _ = decoder.release() }

        let decodedSizes = Mutex<[(Int32, Int32)]>([])
        decoder.setCallback { frame in
            decodedSizes.withLock { $0.append((frame.width, frame.height)) }
        }
        #expect(decoder.startDecode(withNumberOfCores: 1) == 0)

        let firstKeyframe = makeEncodedImage(data: keyframeAnnexB, frameType: .videoFrameKey, timestamp: 1000)
        let firstStatus = decoder.decode(
            firstKeyframe,
            missingFrames: false,
            codecSpecificInfo: nil,
            renderTimeMs: 0
        )
        #expect(firstStatus == -1)
        let initialSizes = decodedSizes.withLock { $0 }
        #expect(initialSizes.isEmpty)

        // Output-format rejection happened at first frame: intervening non-keyframes must
        // be rejected, and the next keyframe must succeed using the fallback candidate.
        let interFrame = makeEncodedImage(
            data: Data([0, 0, 0, 1, 0x02, 0x01, 0xAA]),
            frameType: .videoFrameDelta,
            timestamp: 2000
        )
        #expect(
            decoder.decode(
                interFrame,
                missingFrames: false,
                codecSpecificInfo: nil,
                renderTimeMs: 0
            ) == -1
        )

        let retryKeyframe = makeEncodedImage(data: keyframeAnnexB, frameType: .videoFrameKey, timestamp: 3000)
        let retryStatus = decoder.decode(
            retryKeyframe,
            missingFrames: false,
            codecSpecificInfo: nil,
            renderTimeMs: 0
        )
        #expect(retryStatus == 0)

        let sizes = decodedSizes.withLock { $0 }
        #expect(sizes.count == 1)
        #expect(sizes.first?.0 == 64)
        #expect(sizes.first?.1 == 64)
    }

    private func makeEncodedImage(
        data: Data,
        frameType: LKRTCFrameType,
        timestamp: UInt32
    ) -> LKRTCEncodedImage {
        let image = LKRTCEncodedImage()
        image.buffer = data
        image.frameType = frameType
        image.timeStamp = timestamp
        return image
    }

    private func encodeSingleHEVCKeyframe(width: Int, height: Int) throws -> Data {
        var compressionSession: VTCompressionSession?
        let createStatus = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &compressionSession
        )
        try #require(createStatus == noErr)
        let session = try #require(compressionSession)
        defer { VTCompressionSessionInvalidate(session) }

        var pixelBuffer: CVPixelBuffer?
        let bufferStatus = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &pixelBuffer
        )
        try #require(bufferStatus == kCVReturnSuccess)
        let imageBuffer = try #require(pixelBuffer)

        let encodedAnnexB = Mutex<Data?>(nil)
        let encodeStatus = VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: imageBuffer,
            presentationTimeStamp: .zero,
            duration: CMTime(value: 1, timescale: 30),
            frameProperties: [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary,
            infoFlagsOut: nil
        ) { status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else { return }
            encodedAnnexB.withLock { $0 = Self.extractAnnexB(from: sampleBuffer) }
        }
        try #require(encodeStatus == noErr)
        try #require(VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid) == noErr)
        return try #require(encodedAnnexB.withLock { $0 })
    }

    private static func extractAnnexB(from sampleBuffer: CMSampleBuffer) -> Data? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer)
        else {
            return nil
        }

        let startCode = Data([0, 0, 0, 1])
        var result = Data()

        var parameterSetCount = 0
        let countStatus = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
            formatDescription,
            parameterSetIndex: 0,
            parameterSetPointerOut: nil,
            parameterSetSizeOut: nil,
            parameterSetCountOut: &parameterSetCount,
            nalUnitHeaderLengthOut: nil
        )
        guard countStatus == noErr, parameterSetCount > 0 else { return nil }
        for index in 0 ..< parameterSetCount {
            var pointer: UnsafePointer<UInt8>?
            var size = 0
            let status = CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(
                formatDescription,
                parameterSetIndex: index,
                parameterSetPointerOut: &pointer,
                parameterSetSizeOut: &size,
                parameterSetCountOut: nil,
                nalUnitHeaderLengthOut: nil
            )
            guard status == noErr, let pointer, size > 0 else { return nil }
            result.append(startCode)
            result.append(pointer, count: size)
        }

        var totalLength = 0
        var rawPointer: UnsafeMutablePointer<CChar>?
        let dataStatus = CMBlockBufferGetDataPointer(
            dataBuffer,
            atOffset: 0,
            lengthAtOffsetOut: nil,
            totalLengthOut: &totalLength,
            dataPointerOut: &rawPointer
        )
        guard dataStatus == noErr, let rawPointer else { return nil }
        let bytes = UnsafeRawPointer(rawPointer).assumingMemoryBound(to: UInt8.self)
        var offset = 0
        while offset + 4 <= totalLength {
            let length = (Int(bytes[offset]) << 24)
                | (Int(bytes[offset + 1]) << 16)
                | (Int(bytes[offset + 2]) << 8)
                | Int(bytes[offset + 3])
            offset += 4
            guard length > 0, offset + length <= totalLength else { return nil }
            result.append(startCode)
            result.append(bytes.advanced(by: offset), count: length)
            offset += length
        }
        return result.isEmpty ? nil : result
    }

    private func makeHEVCFormatDescription(
        extensions: [CFString: Any]?
    ) throws -> CMVideoFormatDescription {
        var format: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            codecType: kCMVideoCodecType_HEVC,
            width: 1920,
            height: 1080,
            extensions: extensions as CFDictionary?,
            formatDescriptionOut: &format
        )
        try #require(status == noErr)
        return try #require(format)
    }
}
