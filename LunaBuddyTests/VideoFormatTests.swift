import AVFoundation
import Testing
@testable import LunaBuddy

@Suite("Luna HEVC formats")
struct VideoFormatTests {
    @Test func recognizesPlainSDRAndHLGWithoutInventingDolbyVision() throws {
        let sdr = try LunaVideoFormat(format(color: .sdr709, depth: 10))
        let sdr8 = try LunaVideoFormat(format(color: .sdr709, depth: 8))
        let hlg = try LunaVideoFormat(format(color: .hlg2020, depth: 10))
        #expect(sdr.color == .sdr709 && sdr.bitDepth == 10 && !sdr.isDolbyVision)
        #expect(sdr8.color == .sdr709 && sdr8.bitDepth == 8 && !sdr8.isDolbyVision)
        #expect(hlg.color == .hlg2020 && hlg.bitDepth == 10 && !hlg.isDolbyVision)
        #expect(throws: MediaPreparationError.self) { try hlg.checkAgainst(sdr) }
        #expect(throws: MediaPreparationError.self) { try sdr8.checkAgainst(sdr) }
    }

    @Test func rejectsUnknownDolbyVisionRatherThanTreatingItAsPlainHLG() throws {
        let compatible = Data([1, 0, 16, (5 << 3) | 5, 0x40] + Array(repeating: 0, count: 19))
        let dv = try LunaVideoFormat(format(color: .hlg2020, depth: 10, dolby: compatible))
        let hlg = try LunaVideoFormat(format(color: .hlg2020, depth: 10))
        #expect(dv.dolbyConfig == compatible)
        #expect(throws: MediaPreparationError.self) { try hlg.checkAgainst(dv) }
        let other = Data([1, 0, 16, (5 << 3) | 5, 0x10] + Array(repeating: 0, count: 19))
        #expect(throws: MediaPreparationError.self) { try LunaVideoFormat(format(color: .hlg2020, depth: 10, dolby: other)) }
    }

    private func format(color: LunaVideoFormat.Color, depth: Int, dolby: Data? = nil) throws -> CMFormatDescription {
        var hvcc = Data(repeating: 0, count: 23)
        hvcc[0] = 1
        hvcc[1] = depth == 10 ? 2 : 1
        hvcc[16] = 0xfd
        hvcc[17] = 0xf8 | UInt8(depth - 8)
        hvcc[18] = hvcc[17]
        hvcc[21] = 3
        var atoms = ["hvcC": hvcc]
        atoms["dvvC"] = dolby
        let extensions: [String: Any] = [
            kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms as String: atoms,
            kCMFormatDescriptionExtension_BitsPerComponent as String: depth,
            kCMFormatDescriptionExtension_FullRangeVideo as String: false,
            kCMFormatDescriptionExtension_ColorPrimaries as String: color.primaries,
            kCMFormatDescriptionExtension_TransferFunction as String: color.transfer,
            kCMFormatDescriptionExtension_YCbCrMatrix as String: color.matrix,
            kCMFormatDescriptionExtension_ChromaLocationTopField as String: kCVImageBufferChromaLocation_Left,
            kCMFormatDescriptionExtension_FieldCount as String: 1
        ]
        var result: CMFormatDescription?
        let status = CMVideoFormatDescriptionCreate(allocator: nil, codecType: kCMVideoCodecType_HEVC,
                                                    width: 1920, height: 1080, extensions: extensions as CFDictionary,
                                                    formatDescriptionOut: &result)
        #expect(status == noErr)
        return try #require(result)
    }
}
