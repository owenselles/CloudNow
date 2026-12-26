import AVFoundation
import CoreMedia
import CoreVideo
import UIKit
import VideoToolbox

nonisolated struct LocalVideoCapabilities: Equatable {
    let supportsHardware10BitDecode: Bool
    let supportsHDRRendering: Bool
    let supportsExtendedDynamicRange: Bool
    let displaySupportsHDR: Bool
    let supportedPixelFormats: Set<OSType>
    let supportedCodecs: Set<VideoCodec>

    @MainActor static func detect(codec: VideoCodec?) -> LocalVideoCapabilities {
        let hevcHardwareDecode = VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        let displayEDRHeadroom: CGFloat = if #available(tvOS 16.0, *) {
            UIApplication.shared.connectedScenes
                .compactMap { ($0 as? UIWindowScene)?.screen }
                .first?
                .potentialEDRHeadroom ?? 1
        } else {
            1
        }
        // tvOS switches the whole display into HDR for HDR content rather than compositing
        // EDR, so potentialEDRHeadroom reports 1.0 even on a 4K-HDR display. AVPlayer's
        // availableHDRModes reflects the connected display's actual HDR capability
        // (empty == SDR-only), which is the correct signal on tvOS.
        let displaySupportsHDR = AVPlayer.eligibleForHDRPlayback || displayEDRHeadroom > 1.0
        var codecs: Set<VideoCodec> = [.h264]
        if hevcHardwareDecode {
            codecs.insert(.h265)
        }

        return LocalVideoCapabilities(
            supportsHardware10BitDecode: hevcHardwareDecode && codec != .av1,
            supportsHDRRendering: displaySupportsHDR,
            supportsExtendedDynamicRange: displayEDRHeadroom > 1.0,
            displaySupportsHDR: displaySupportsHDR,
            supportedPixelFormats: [
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
            ],
            supportedCodecs: codecs
        )
    }
}

nonisolated enum VideoDecoderPath: String, Codable, Equatable {
    case hardware
    case softwareI420
    case unknown
}

nonisolated struct DecodedVideoFormat: Codable, Equatable {
    var mode: DetectedColorMode
    let width: Int
    let height: Int
    let pixelFormat: OSType
    let pixelFormatName: String
    var bitDepth: Int?
    let transferFunction: String?
    let colorPrimaries: String?
    let yCbCrMatrix: String?
    let colorRange: String?
    let hasDisplayColorVolumeMetadata: Bool
    let hasContentLightLevelMetadata: Bool
    let decoderPath: VideoDecoderPath

    /// Sampling of the decoded buffer; independent of the requested stream format.
    var chromaFormat: ChromaFormat? {
        DecodedVideoFormatInspector.chromaFormat(for: pixelFormat)
    }

    @MainActor var metadataDiagnosticSummary: String {
        L10n.metadataDiagnosticSummary(
            transferFunction: transferFunction,
            colorPrimaries: colorPrimaries,
            yCbCrMatrix: yCbCrMatrix,
            hasDisplayColorVolumeMetadata: hasDisplayColorVolumeMetadata,
            hasContentLightLevelMetadata: hasContentLightLevelMetadata
        )
    }
}

nonisolated struct VideoFormatSignature: Hashable {
    let width: Int
    let height: Int
    let pixelFormat: OSType
    let bitDepth: Int?
    let transferFunction: String?
    let colorPrimaries: String?
    let yCbCrMatrix: String?
    let colorRange: String?
    let decoderPath: VideoDecoderPath
}

/// Reuses the immutable Core Media format description and decoded color metadata while
/// consecutive pixel buffers have the same image-buffer format. The Core Media match check
/// compares the common image-buffer attachment keys without copying every attachment or
/// allocating their diagnostic string representations on every decoded frame.
nonisolated struct DecodedVideoFormatInspectionCache: @unchecked Sendable {
    struct Resolution: @unchecked Sendable {
        let format: DecodedVideoFormat
        let formatDescription: CMVideoFormatDescription
        let didInspect: Bool
    }

    private var cachedFormat: DecodedVideoFormat?
    private(set) var cachedFormatDescription: CMVideoFormatDescription?
    private var cachedDecoderPath: VideoDecoderPath?

    /// Verify the format once at a GFN display transition, outside the frame loop.
    var gfnDisplayFormat: DecodedVideoFormat? {
        guard var format = cachedFormat else { return nil }
        let verified = DecodedVideoFormatInspector.describe(
            pixelFormat: format.pixelFormat,
            transferFunction: format.transferFunction,
            colorPrimaries: format.colorPrimaries,
            verifyBitDepth: true
        )
        format.bitDepth = verified.bitDepth
        format.mode = format.decoderPath == .softwareI420 ? .sdr8 : verified.mode
        return format
    }

    mutating func resolve(
        pixelBuffer: CVPixelBuffer,
        decoderPath: VideoDecoderPath
    ) -> Resolution? {
        if cachedDecoderPath == decoderPath,
           let cachedFormat,
           let cachedFormatDescription,
           CMVideoFormatDescriptionMatchesImageBuffer(
               cachedFormatDescription,
               imageBuffer: pixelBuffer
           )
        {
            return Resolution(
                format: cachedFormat,
                formatDescription: cachedFormatDescription,
                didInspect: false
            )
        }

        var formatDescription: CMVideoFormatDescription?
        let status = CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil,
            imageBuffer: pixelBuffer,
            formatDescriptionOut: &formatDescription
        )
        guard status == noErr, let formatDescription else { return nil }

        let format = DecodedVideoFormatInspector.inspect(
            pixelBuffer: pixelBuffer,
            decoderPath: decoderPath
        )
        cachedFormat = format
        cachedFormatDescription = formatDescription
        cachedDecoderPath = decoderPath
        return Resolution(
            format: format,
            formatDescription: formatDescription,
            didInspect: true
        )
    }

    mutating func reset() {
        cachedFormat = nil
        cachedFormatDescription = nil
        cachedDecoderPath = nil
    }
}

nonisolated enum DecodedVideoFormatInspector {
    struct PixelFormatDescription: Equatable {
        let mode: DetectedColorMode
        let pixelFormatName: String
        let bitDepth: Int?
        let colorRange: String?
    }

    static func inspect(pixelBuffer: CVPixelBuffer, decoderPath: VideoDecoderPath) -> DecodedVideoFormat {
        let pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer)
        let transferFunction = propagatedAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey)
        let colorPrimaries = propagatedAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey)
        let yCbCrMatrix = propagatedAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey)
        let description = describe(
            pixelFormat: pixelFormat,
            transferFunction: transferFunction,
            colorPrimaries: colorPrimaries
        )

        return DecodedVideoFormat(
            mode: decoderPath == .softwareI420 ? .sdr8 : description.mode,
            width: CVPixelBufferGetWidth(pixelBuffer),
            height: CVPixelBufferGetHeight(pixelBuffer),
            pixelFormat: pixelFormat,
            pixelFormatName: description.pixelFormatName,
            bitDepth: description.bitDepth,
            transferFunction: transferFunction,
            colorPrimaries: colorPrimaries,
            yCbCrMatrix: yCbCrMatrix,
            colorRange: description.colorRange,
            hasDisplayColorVolumeMetadata: attachmentExists(pixelBuffer, kCVImageBufferMasteringDisplayColorVolumeKey),
            hasContentLightLevelMetadata: attachmentExists(pixelBuffer, kCVImageBufferContentLightLevelInfoKey),
            decoderPath: decoderPath
        )
    }

    static func describe(
        pixelFormat: OSType,
        transferFunction: String?,
        colorPrimaries: String?,
        verifyBitDepth: Bool = false
    ) -> PixelFormatDescription {
        let bitDepth = bitDepth(for: pixelFormat, verifyBitDepth: verifyBitDepth)
        return PixelFormatDescription(
            mode: verifyBitDepth && bitDepth != 8 && bitDepth != 10 ? .unknown : classify(
                bitDepth: bitDepth,
                transferFunction: transferFunction,
                colorPrimaries: colorPrimaries
            ),
            pixelFormatName: fourCC(pixelFormat),
            bitDepth: bitDepth,
            colorRange: colorRange(for: pixelFormat)
        )
    }

    static func signature(for format: DecodedVideoFormat) -> VideoFormatSignature {
        VideoFormatSignature(
            width: format.width,
            height: format.height,
            pixelFormat: format.pixelFormat,
            bitDepth: format.bitDepth,
            transferFunction: format.transferFunction,
            colorPrimaries: format.colorPrimaries,
            yCbCrMatrix: format.yCbCrMatrix,
            colorRange: format.colorRange,
            decoderPath: format.decoderPath
        )
    }

    private static func classify(
        bitDepth: Int?,
        transferFunction: String?,
        colorPrimaries: String?
    ) -> DetectedColorMode {
        let isTenBit = (bitDepth ?? 0) >= 10
        let isPQ = transferFunction == string(kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ)
        let isBT2020 = colorPrimaries == string(kCVImageBufferColorPrimaries_ITU_R_2020)
        let isKnownSDRTransfer = isSDRTransferFunction(transferFunction)

        if isTenBit, isPQ, isBT2020 {
            return .hdr10
        }
        if isTenBit {
            return isKnownSDRTransfer ? .sdr10 : .unknown10Bit
        }
        if bitDepth == 8 {
            return isKnownSDRTransfer ? .sdr8 : .unknown8Bit
        }
        return .unknown8Bit
    }

    private static func isSDRTransferFunction(_ transferFunction: String?) -> Bool {
        guard let transferFunction else { return false }
        let knownValues = [
            string(kCVImageBufferTransferFunction_ITU_R_709_2),
            string(kCVImageBufferTransferFunction_SMPTE_240M_1995),
            string(kCVImageBufferTransferFunction_sRGB),
            "IEC_sRGB", // Observed from VideoToolbox on tvOS simulator for 8-bit BT.709 frames.
        ]
        return knownValues.contains(transferFunction)
    }

    private static func propagatedAttachment(_ pixelBuffer: CVPixelBuffer, _ key: CFString) -> String? {
        var mode: CVAttachmentMode = .shouldNotPropagate
        guard let value = CVBufferCopyAttachment(pixelBuffer, key, &mode),
              mode == .shouldPropagate
        else {
            return nil
        }
        return string(value)
    }

    private static func attachmentExists(_ pixelBuffer: CVPixelBuffer, _ key: CFString) -> Bool {
        CVBufferCopyAttachment(pixelBuffer, key, nil) != nil
    }

    /// 'p420' — kCVPixelFormatType_420YpCbCr10PackedBiPlanarVideoRange. Not exposed in the
    /// tvOS SDK, but VideoToolbox emits it as the native 10-bit HEVC output format.
    private static let packed10BitBiPlanarVideoRange: OSType = 0x7034_3230

    /// 'p444' — packed 10-bit 4:4:4 video range, observed from VideoToolbox on Apple TV.
    /// CoreVideo's format description confirms full-resolution chroma; no public SDK constant exists.
    private static let packed44410BitBiPlanarVideoRange: OSType = 0x7034_3434

    /// '&xv4' / '&xf4' — lossless-compressed packed 10-bit 4:4:4 bi-planar formats observed
    /// from VideoToolbox on Apple Silicon (A15 / M2).
    private static let lossless44410BitPackedBiPlanarVideoRange: OSType = 0x2678_7634
    private static let lossless44410BitPackedBiPlanarFullRange: OSType = 0x2678_6634

    static func chromaFormat(for pixelFormat: OSType) -> ChromaFormat? {
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8Planar,
             kCVPixelFormatType_420YpCbCr8PlanarFullRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange,
             packed10BitBiPlanarVideoRange:
            .yuv420
        case kCVPixelFormatType_444YpCbCr8,
             kCVPixelFormatType_444YpCbCr10,
             kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
             packed44410BitBiPlanarVideoRange,
             lossless44410BitPackedBiPlanarVideoRange,
             lossless44410BitPackedBiPlanarFullRange:
            .yuv444
        default:
            nil
        }
    }

    private static func colorRange(for pixelFormat: OSType) -> String? {
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8Planar,
             kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr8,
             kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             packed10BitBiPlanarVideoRange,
             packed44410BitBiPlanarVideoRange,
             lossless44410BitPackedBiPlanarVideoRange:
            "Video"
        case kCVPixelFormatType_420YpCbCr8PlanarFullRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
             lossless44410BitPackedBiPlanarFullRange:
            "Full"
        default:
            nil
        }
    }

    private static func bitDepth(for pixelFormat: OSType, verifyBitDepth: Bool) -> Int? {
        switch pixelFormat {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr8BiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr8,
             kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
            return 8
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_420YpCbCr10BiPlanarFullRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarVideoRange,
             kCVPixelFormatType_Lossless_420YpCbCr10PackedBiPlanarFullRange,
             kCVPixelFormatType_444YpCbCr10,
             kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange,
             kCVPixelFormatType_444YpCbCr10BiPlanarFullRange,
             packed10BitBiPlanarVideoRange,
             packed44410BitBiPlanarVideoRange,
             lossless44410BitPackedBiPlanarVideoRange,
             lossless44410BitPackedBiPlanarFullRange:
            return 10
        default:
            if verifyBitDepth {
                let description = CVPixelFormatDescriptionCreateWithPixelFormatType(nil, pixelFormat) as? [CFString: Any]
                return description?[kCVPixelFormatBitsPerComponent] as? Int
            }
            let name = fourCC(pixelFormat).lowercased()
            // 'x420'-style 10-bit biplanar and 'p420'-style packed 10-bit families.
            if name.hasPrefix("x") || name.hasPrefix("p4") || name.contains("10") {
                return 10
            }
            if name.contains("420") || name.contains("422") || name.contains("444") {
                return 8
            }
            return nil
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

    private static func string(_ value: CFTypeRef) -> String {
        String(describing: value)
    }
}
