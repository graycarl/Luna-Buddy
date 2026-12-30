import AVFoundation
import VideoToolbox

/// Check that one sample carries one base picture and exactly the Dolby Vision
/// metadata its file declares. An unlabelled RPU must not be dropped silently.
struct HEVCFrame {
    private let bytes: Data
    private let rpuRange: Range<Int>?
    private let lengthSize: Int

    var rpu: Data? { rpuRange.map { Data(bytes[$0]) } }

    init(_ sample: CMSampleBuffer, format: LunaVideoFormat) throws {
        let lengthSize = format.nalLengthSize
        guard sample.numSamples == 1 else { throw Self.badFrame }
        let bytes = try compressedBytes(sample)
        var position = 0
        var rpu: Range<Int>?
        var firstSlices = 0
        while position < bytes.count {
            guard bytes.count - position >= lengthSize else { throw Self.badFrame }
            let length = bytes[position..<(position + lengthSize)].reduce(0) { ($0 << 8) | Int($1) }
            let start = position + lengthSize
            guard length >= 2, length <= bytes.count - start else { throw Self.badFrame }
            let end = start + length
            // A single HEVC base layer, valid forbidden bit and temporal_id_plus1.
            guard bytes[start] & 0x81 == 0, bytes[start + 1] & 0xf8 == 0, bytes[start + 1] & 7 != 0 else {
                throw Self.badFrame
            }
            let type = (bytes[start] >> 1) & 63
            if type < 32 {
                guard rpu == nil, length >= 3 else { throw Self.badFrame }
                if bytes[start + 2] & 0x80 != 0 { firstSlices += 1 }
                guard firstSlices == 1 else { throw Self.badFrame }
            } else if type == 62 {
                // Profile 8.4's UNSPEC62 byte-stream RPU follows this picture's slices.
                guard format.isDolbyVision, rpu == nil, firstSlices == 1, length >= 8, length <= 65_536,
                      bytes[start + 2] == 0x19, Self.validRPUChecksum(bytes[(start + 2)..<end]) else {
                    throw Self.badFrame
                }
                rpu = start..<end
            } else if type >= 41 {
                throw Self.badFrame
            }
            position = end
        }
        guard firstSlices == 1, (rpu != nil) == format.isDolbyVision else { throw Self.badFrame }
        self.bytes = bytes
        self.rpuRange = rpu
        self.lengthSize = lengthSize
    }

    /// VT's native DV encoder was observed to rewrite the RPU at a keyframe. Keep
    /// its matching DV sample configuration and HEVC slices, but restore the exact
    /// input RPU into that corresponding (already timing-checked) access unit.
    func restoringRPU(from original: Self, in sample: CMSampleBuffer) throws -> CMSampleBuffer {
        guard let payload = original.rpu, let rpuRange else { throw Self.badFrame }
        guard payload != rpu else { return sample }
        guard UInt64(payload.count) < (1 << (8 * lengthSize)), let format = sample.formatDescription else {
            throw Self.badFrame
        }
        var replacement = Data((0..<lengthSize).reversed().map { UInt8(truncatingIfNeeded: payload.count >> ($0 * 8)) })
        replacement.append(payload)
        var updated = bytes
        updated.replaceSubrange((rpuRange.lowerBound - lengthSize)..<rpuRange.upperBound, with: replacement)
        var block: CMBlockBuffer?
        try checkVT(CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: updated.count, blockAllocator: nil,
            customBlockSource: nil, offsetToData: 0, dataLength: updated.count,
            flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block
        ), "allocate an HEVC access unit")
        guard let block else { throw Self.badFrame }
        try checkVT(updated.withUnsafeBytes {
            CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block, offsetIntoDestination: 0, dataLength: $0.count)
        }, "copy an HEVC access unit")
        var timing = CMSampleTimingInfo(duration: sample.duration, presentationTimeStamp: sample.presentationTimeStamp,
                                        decodeTimeStamp: sample.decodeTimeStamp)
        var size = updated.count
        var result: CMSampleBuffer?
        try checkVT(CMSampleBufferCreateReady(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1,
            sampleTimingEntryCount: 1, sampleTimingArray: &timing,
            sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &result
        ), "rebuild an HEVC sample after RPU restoration")
        guard let result else { throw Self.badFrame }
        // Preserve sync/dependency information as well as buffer-level attachments.
        CMPropagateAttachments(sample, destination: result)
        if let old = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false),
           let new = CMSampleBufferGetSampleAttachmentsArray(result, createIfNecessary: true),
           let source = CFArrayGetValueAtIndex(old, 0), let target = CFArrayGetValueAtIndex(new, 0) {
            CFDictionaryApplyFunction(unsafeBitCast(source, to: CFDictionary.self), { key, value, context in
                guard let context else { return }
                CFDictionarySetValue(Unmanaged<CFMutableDictionary>.fromOpaque(context).takeUnretainedValue(), key, value)
            }, UnsafeMutableRawPointer(mutating: target))
        }
        return result
    }

    private static let crcTable: [UInt32] = (0..<256).map { index in
        var crc = UInt32(index) << 24
        for _ in 0..<8 { crc = (crc << 1) ^ (crc & 0x8000_0000 != 0 ? 0x04C1_1DB7 : 0) }
        return crc
    }

    private static func validRPUChecksum(_ escaped: Data) -> Bool {
        // Remove emulation-prevention bytes before checking the Dolby RPU's
        // CRC-32/MPEG-2. The 0x19 prefix and the CRC/stop-bit trailer are excluded.
        var payload: [UInt8] = []
        payload.reserveCapacity(escaped.count)
        var zeros = 0
        for index in escaped.indices {
            let byte = escaped[index]
            if zeros == 2, byte <= 3 {
                guard byte == 3, index + 1 < escaped.endIndex, escaped[index + 1] <= 3 else { return false }
                zeros = 0
                continue
            }
            payload.append(byte)
            zeros = byte == 0 ? zeros + 1 : 0
        }
        guard payload.count > 6, payload.last == 0x80 else { return false }
        let end = payload.count - 5
        let expected = payload[end..<(end + 4)].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let crc = payload[1..<end].reduce(UInt32.max) { (crc, byte) in
            (crc << 8) ^ crcTable[Int(UInt8(truncatingIfNeeded: crc >> 24) ^ byte)]
        }
        return crc == expected
    }

    private static var badFrame: MediaPreparationError {
        .validation("An HEVC sample has an invalid picture or Dolby Vision metadata that does not match the file's format.")
    }
}

func compressedBytes(_ sample: CMSampleBuffer) throws -> Data {
    guard let block = sample.dataBuffer else { throw MediaPreparationError.validation("Missing sample bytes.") }
    let size = CMBlockBufferGetDataLength(block)
    // Bounded working space, including for malformed media.
    guard size > 0, size <= 32 * 1024 * 1024 else {
        throw MediaPreparationError.validation("The compressed sample exceeds the supported size.")
    }
    var bytes = Data(count: size)
    try checkVT(bytes.withUnsafeMutableBytes {
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
    }, "read compressed sample bytes")
    return bytes
}

func checkVT(_ status: OSStatus, _ operation: String) throws {
    guard status == noErr else { throw MediaPreparationError.processing("Could not \(operation) (OSStatus \(status)).") }
}
