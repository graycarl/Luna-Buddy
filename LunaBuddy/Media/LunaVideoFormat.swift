import AVFoundation
import VideoToolbox

/// Validated source and output format. A present but unsupported Dolby Vision
/// descriptor must never be interpreted as ordinary SDR or HDR.
struct LunaVideoFormat {
    enum Color: CaseIterable {
        case sdr709, hlg2020

        var primaries: CFString {
            self == .sdr709 ? kCVImageBufferColorPrimaries_ITU_R_709_2 : kCVImageBufferColorPrimaries_ITU_R_2020
        }
        var transfer: CFString {
            self == .sdr709 ? kCVImageBufferTransferFunction_ITU_R_709_2 : kCVImageBufferTransferFunction_ITU_R_2100_HLG
        }
        var matrix: CFString {
            self == .sdr709 ? kCVImageBufferYCbCrMatrix_ITU_R_709_2 : kCVImageBufferYCbCrMatrix_ITU_R_2020
        }
    }

    let dolbyConfig: Data?
    let color: Color
    let bitDepth: Int
    let nalLengthSize: Int
    let dimensions: CMVideoDimensions

    var isDolbyVision: Bool { dolbyConfig != nil }

    var pixelFormat: OSType {
        bitDepth == 10 ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    }

    var encoderProfile: CFString {
        bitDepth == 10 ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel
    }

    init(_ format: CMFormatDescription) throws {
        func ext(_ key: CFString) -> CFPropertyList? {
            CMFormatDescriptionGetExtension(format, extensionKey: key)
        }
        guard CMFormatDescriptionGetMediaType(format) == kCMMediaType_Video,
              CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_HEVC,
              let atoms = ext(kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any],
              let hevc = atoms["hvcC"] as? Data, hevc.count >= 23, hevc[0] == 1 else {
            throw MediaPreparationError.unsupported("Expected a supported HEVC video track in an MP4.")
        }
        let config: Data?
        if atoms["dvvC"] != nil || atoms["dvcC"] != nil || atoms["dvwC"] != nil {
            guard atoms["dvcC"] == nil, atoms["dvwC"] == nil,
                  let dv = atoms["dvvC"] as? Data, dv.count == 24,
                  dv[0] == 1, dv[1] == 0, dv[2] >> 1 == 8,
                  dv[3] & 7 == 5, dv[4] == 0x40,
                  (1...13).contains((dv[2] & 1) << 5 | dv[3] >> 3),
                  dv.dropFirst(5).allSatisfy({ $0 == 0 }) else {
                throw MediaPreparationError.unsupported("Only single-layer Dolby Vision 8.4 is supported; this video was not downgraded.")
            }
            config = dv
        } else {
            config = nil
        }
        let depth = Int(hevc[17] & 7) + 8
        let profile = hevc[1] & 31
        let declaredDepth = ext(kCMFormatDescriptionExtension_BitsPerComponent) as? Int
        let chromaLocation = ext(kCMFormatDescriptionExtension_ChromaLocationTopField) as? String
        let fieldCount = ext(kCMFormatDescriptionExtension_FieldCount) as? Int
        guard (profile == 1 && depth == 8) || (profile == 2 && [8, 10].contains(depth)),
              hevc[16] & 3 == 1, hevc[18] & 7 == hevc[17] & 7,
              (declaredDepth ?? depth) == depth,
              ext(kCMFormatDescriptionExtension_FullRangeVideo) as? Bool == false,
              (chromaLocation ?? (kCVImageBufferChromaLocation_Left as String)) == (kCVImageBufferChromaLocation_Left as String),
              (fieldCount ?? 1) == 1 else {
            throw MediaPreparationError.unsupported("Expected progressive, limited-range, 8- or 10-bit HEVC 4:2:0.")
        }
        guard let color = Color.allCases.first(where: {
            ext(kCMFormatDescriptionExtension_ColorPrimaries) as? String == ($0.primaries as String) &&
            ext(kCMFormatDescriptionExtension_TransferFunction) as? String == ($0.transfer as String) &&
            ext(kCMFormatDescriptionExtension_YCbCrMatrix) as? String == ($0.matrix as String)
        }), color == .sdr709 || depth == 10 else {
            throw MediaPreparationError.unsupported("Expected Rec.709 SDR or 10-bit BT.2020 HLG; this video was not converted to another color space.")
        }
        if config != nil, color != .hlg2020 || depth != 10 || declaredDepth != 10 || chromaLocation == nil || fieldCount != 1 {
            throw MediaPreparationError.unsupported("Dolby Vision 8.4 requires 10-bit BT.2020 HLG.")
        }
        if config == nil, ext(kCMFormatDescriptionExtension_MasteringDisplayColorVolume) != nil ||
            ext(kCMFormatDescriptionExtension_ContentLightLevelInfo) != nil || atoms["mdcv"] != nil || atoms["clli"] != nil {
            throw MediaPreparationError.unsupported("This non-Dolby Vision file has HDR metadata that cannot be preserved.")
        }
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        let raster = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))
        let aperture = CMVideoFormatDescriptionGetCleanAperture(format, originIsAtTopLeft: true)
        guard (raster == CGSize(width: 1920, height: 1080) || raster == CGSize(width: 3840, height: 2160)),
              aperture == CGRect(origin: .zero, size: raster),
              CMVideoFormatDescriptionGetPresentationDimensions(format, usePixelAspectRatio: true, useCleanAperture: true) == raster else {
            throw MediaPreparationError.unsupported("Only square-pixel 1080p and 4K with an unaltered clean aperture are verified.")
        }
        let length = Int(hevc[21] & 3) + 1
        guard [1, 2, 4].contains(length) else {
            throw MediaPreparationError.unsupported("The HEVC NAL length field is not supported.")
        }
        self.dolbyConfig = config
        self.color = color
        self.bitDepth = depth
        self.dimensions = dimensions
        self.nalLengthSize = length
    }

    func checkAgainst(_ original: Self) throws {
        guard dolbyConfig == original.dolbyConfig, color == original.color, bitDepth == original.bitDepth,
              dimensions.width == original.dimensions.width, dimensions.height == original.dimensions.height else {
            throw MediaPreparationError.validation("The color, bit depth, Dolby Vision configuration, or video dimensions changed.")
        }
    }
}
