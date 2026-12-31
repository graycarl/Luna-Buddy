import AVFoundation
import VideoToolbox

/// Hardware HEVC compression for continuous Luna video at a supported resolution with optional
/// stereo AAC. Preserve SDR, HLG, or Dolby Vision as captured; never downgrade.
enum LunaVideo {
    static func prepare(source: URL, output: URL, progress: @escaping @Sendable (Double) -> Void) async throws {
        guard source.pathExtension.lowercased() == "mp4", output.pathExtension.lowercased() == "mp4" else {
            throw MediaPreparationError.unsupported("Video preparation requires an MP4 source and destination.")
        }
        let sourceHeaders = try MP4Headers(source)
        let input = try await LunaAsset(source)
        let codec = try HardwareVideoCodec(formatDescription: input.video.format, input: input.format, fps: input.fps)
        try await transcode(input, headers: sourceHeaders, output: output, codec: codec, progress: progress)
        try Task.checkCancellation()
        let stagedHeaders = try MP4Headers(output)
        try stagedHeaders.checkTimeline(against: sourceHeaders)
        try stagedHeaders.restoreCreationTimes(from: sourceHeaders, at: output)
        // The MP4 writer can discard QuickTime camera tags. Add only verified
        // source values to their respective final container scopes.
        try MP4Headers.writeCameraMetadata(input.cameraMetadata, to: output)
        let finalHeaders = try MP4Headers(output)
        try finalHeaders.checkTimeline(against: sourceHeaders)
        try finalHeaders.checkCreationTimes(against: sourceHeaders)
        try await verify(input, output: output, progress: progress)
        let sourceSize = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let outputSize = try output.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard outputSize > 0, outputSize < sourceSize else {
            throw MediaPreparationError.validation("The verified encode is not smaller than the source.")
        }
    }

    private static func transcode(
        _ input: LunaAsset, headers: MP4Headers, output: URL, codec: HardwareVideoCodec,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let video = try CompressedTrackReader(asset: input.asset, track: input.video.track)
        let audio = try input.audio.map { try CompressedTrackReader(asset: input.asset, track: $0.track) }
        let writer = try AVAssetWriter(outputURL: output, fileType: .mp4)
        defer { if writer.status == .writing { writer.cancelWriting() } }
        writer.shouldOptimizeForNetworkUse = false
        // Allows both the AAC 48 kHz and video 60 kHz sample timestamps to be
        // represented exactly. Other compatible source scales are handled too.
        writer.movieTimeScale = try commonTimescale(input.video.scale, input.audio?.scale ?? input.video.scale)
        writer.metadata = [input.creationMetadata]
        var clock = VideoClock(expectedEnd: input.video.range.end)
        var pending: [HardwareVideoCodec.PendingFrame] = []
        var sourceEnded = false
        func nextEncoded() throws -> CMSampleBuffer? {
            // Decode the next frames while the encoder works. Bound the queue so
            // the encoder cannot retain unbounded pixel buffers under backpressure.
            while pending.count < 8, !sourceEnded {
                try Task.checkCancellation()
                guard let frame = try video.next() else {
                    try clock.checkEnd()
                    sourceEnded = true
                    break
                }
                try clock.accept(frame, format: input.video.format)
                pending.append(try codec.submit(frame))
            }
            guard !pending.isEmpty else { return nil }
            // Handler order is irrelevant: validate and write in source order.
            return try codec.finish(pending.removeFirst())
        }
        guard let firstEncoded = try autoreleasepool(invoking: nextEncoded),
              let encodedFormat = firstEncoded.formatDescription else {
            throw MediaPreparationError.validation("The hardware encoder produced no format description.")
        }
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: encodedFormat)
        videoInput.transform = input.transform
        videoInput.mediaTimeScale = input.video.scale
        guard writer.canAdd(videoInput) else { throw MediaPreparationError.processing("Cannot add the HEVC video track to the MP4 writer.") }
        writer.add(videoInput)
        let audioInput = try input.audio.map { audio -> AVAssetWriterInput in
            let result = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: audio.format)
            guard writer.canAdd(result) else { throw MediaPreparationError.processing("Cannot add the original AAC track to the MP4 writer.") }
            writer.add(result)
            return result
        }
        guard writer.startWriting() else { throw writerFailure(writer) }
        writer.startSession(atSourceTime: .zero)

        var pendingVideo: CMSampleBuffer? = firstEncoded
        var videoDone = false
        var audioDone = audio == nil
        var firstAudio = true
        let timer = ContinuousClock()
        var lastAdvance = timer.now
        while !videoDone || !audioDone {
            try Task.checkCancellation()
            guard writer.status == .writing else { throw writerFailure(writer) }
            var advanced = false
            try autoreleasepool {
                if let audio, let audioInput, !audioDone, audioInput.isReadyForMoreMediaData {
                    if let buffer = try audio.next() {
                        guard buffer.formatDescription == input.audio?.format else {
                            throw MediaPreparationError.validation("The AAC format changed within the source track.")
                        }
                        try normalizeLunaAACPriming(buffer, first: firstAudio)
                        firstAudio = false
                        guard audioInput.append(buffer) else { throw writerFailure(writer) }
                    } else {
                        guard !firstAudio else { throw MediaPreparationError.validation("The source AAC track is empty.") }
                        audioInput.markAsFinished()
                        audioDone = true
                    }
                    advanced = true
                }
                if !videoDone, videoInput.isReadyForMoreMediaData {
                    if let encoded = pendingVideo {
                        guard videoInput.append(encoded) else { throw writerFailure(writer) }
                        pendingVideo = nil
                    } else if let encoded = try nextEncoded() {
                        guard videoInput.append(encoded) else { throw writerFailure(writer) }
                        let end = encoded.presentationTimeStamp + encoded.duration
                        progress(0.80 * min(1, end.seconds / input.video.range.end.seconds))
                    } else {
                        videoInput.markAsFinished()
                        videoDone = true
                    }
                    advanced = true
                }
            }
            if advanced {
                lastAdvance = timer.now
            } else {
                guard lastAdvance.duration(to: timer.now) < .seconds(30) else {
                    throw MediaPreparationError.processing("The MP4 writer stopped accepting media samples.")
                }
                try await Task.sleep(for: .milliseconds(2))
            }
        }
        try Task.checkCancellation()
        writer.endSession(atSourceTime: headers.movie.duration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writerFailure(writer) }
        progress(0.81)
    }

    private static func verify(
        _ input: LunaAsset, output: URL, progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let encoded = try await LunaAsset(output)
        try encoded.format.checkAgainst(input.format)
        guard encoded.creation == input.creation, encoded.duration == input.duration,
              encoded.fps == input.fps, encoded.transform == input.transform,
              encoded.displaySize == input.displaySize,
              encoded.video.matchesTimeline(input.video),
              encoded.cameraMetadata == input.cameraMetadata else {
            throw MediaPreparationError.validation("Capture date, geometry, video timing, or camera/lens metadata changed.")
        }
        let sourceVideo = try CompressedTrackReader(asset: input.asset, track: input.video.track)
        let outputVideo = try CompressedTrackReader(asset: encoded.asset, track: encoded.video.track)
        var clock = VideoClock(expectedEnd: input.video.range.end)
        while try autoreleasepool(invoking: {
            try Task.checkCancellation()
            let a = try sourceVideo.next()
            let b = try outputVideo.next()
            guard let a, let b else {
                guard a == nil, b == nil else { throw MediaPreparationError.validation("Video frame counts do not match.") }
                return false
            }
            try clock.accept(a, format: input.video.format)
            guard b.formatDescription == encoded.video.format,
                  FrameTiming(b) == FrameTiming(a),
                  try HEVCFrame(b, format: encoded.format).rpu == HEVCFrame(a, format: input.format).rpu else {
                throw MediaPreparationError.validation("Timing or Dolby Vision RPU changed at video frame \(clock.count).")
            }
            progress(0.81 + 0.13 * min(1, clock.nextPTS.seconds / input.video.range.end.seconds))
            return true
        }) {}
        try clock.checkEnd()

        switch (input.audio, encoded.audio) {
        case (nil, nil): break
        case let (a?, b?):
            guard b.matchesTimeline(a), try audioCodecCookie(b.format) == audioCodecCookie(a.format) else {
                throw MediaPreparationError.validation("The AAC configuration, priming, or A/V alignment changed.")
            }
            var source = AudioPacketCursor(reader: try CompressedTrackReader(asset: input.asset, track: a.track), format: a.format)
            var output = AudioPacketCursor(reader: try CompressedTrackReader(asset: encoded.asset, track: b.track), format: b.format)
            var count = 0
            while try autoreleasepool(invoking: {
                try Task.checkCancellation()
                let original = try source.next()
                let staged = try output.next()
                guard original == staged else {
                    throw MediaPreparationError.validation("AAC packet bytes or timing changed at packet \(count + 1).")
                }
                guard let original else { return false }
                count += 1
                progress(0.94 + 0.05 * min(1, original.timing.presentation.seconds / a.range.end.seconds))
                return true
            }) {}
            guard count > 0 else { throw MediaPreparationError.validation("The output AAC track is empty.") }
        default:
            throw MediaPreparationError.validation("The audio track was added or lost.")
        }
    }

    private static func writerFailure(_ writer: AVAssetWriter) -> Error {
        writer.error ?? MediaPreparationError.processing("The MP4 writer did not complete.")
    }

    private static func commonTimescale(_ a: Int32, _ b: Int32) throws -> Int32 {
        guard a > 0, b > 0 else { throw MediaPreparationError.validation("Invalid source timescale.") }
        var x = a, y = b
        while y != 0 { (x, y) = (y, x % y) }
        guard let scale = Int32(exactly: Int64(a / x) * Int64(b)) else {
            throw MediaPreparationError.unsupported("The track timescales cannot be combined without rounding.")
        }
        return scale
    }

    private static func normalizeLunaAACPriming(_ sample: CMSampleBuffer, first: Bool) throws {
        let start = CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart, attachmentModeOut: nil)
        let end = CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_TrimDurationAtEnd, attachmentModeOut: nil)
        guard end == nil else { throw MediaPreparationError.unsupported("The AAC track has an unverified trim at its end.") }
        if let start {
            guard first, CFGetTypeID(start) == CFDictionaryGetTypeID(),
                  CMTimeMakeFromDictionary(unsafeDowncast(start, to: CFDictionary.self)) == CMTime(value: 2112, timescale: 48_000) else {
                throw MediaPreparationError.unsupported("The AAC track has an unverified priming edit.")
            }
            // In the supported zero-media-offset MP4, AVFoundation infers 2,112
            // priming frames. Appending this attachment would also shorten the
            // container edit, causing AVFoundation to trim a second time on reopen.
            // Keep all raw AAC packets; verification checks BOTH timelines.
            CMRemoveAttachment(sample, key: kCMSampleBufferAttachmentKey_TrimDurationAtStart)
        }
    }
}

private struct LunaAsset {
    let asset: AVURLAsset
    let video: TrackLayout
    let audio: TrackLayout?
    let format: LunaVideoFormat
    let fps: Float
    let transform: CGAffineTransform
    let displaySize: CGSize
    let duration: CMTime
    let creation: Date
    let creationMetadata: AVMetadataItem
    let cameraMetadata: LunaCameraMetadata

    init(_ url: URL) async throws {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let tracks = try await asset.load(.tracks)
        let video = tracks.filter { $0.mediaType == .video }
        let audio = tracks.filter { $0.mediaType == .audio }
        guard video.count == 1, let videoTrack = video.first,
              audio.count <= 1, video.count + audio.count == tracks.count else {
            throw MediaPreparationError.unsupported("Expected one video track and at most one AAC track.")
        }
        let videoLayout = try await TrackLayout(videoTrack)
        let format = try LunaVideoFormat(videoLayout.format)
        let audioLayout: TrackLayout?
        if let track = audio.first {
            let layout = try await TrackLayout(track)
            _ = try audioCodecCookie(layout.format)
            audioLayout = layout
        } else {
            audioLayout = nil
        }
        let (fps, transform, displaySize, videoMetadata) = try await videoTrack.load(.nominalFrameRate, .preferredTransform, .naturalSize, .metadata)
        let (duration, date, metadata) = try await asset.load(.duration, .creationDate, .metadata)
        guard fps.isFinite, fps > 0, fps <= 60.01, duration.isNumeric, duration > .zero,
              let creation = try await date?.load(.dateValue) else {
            throw MediaPreparationError.unsupported("A valid capture date and frame rate up to 60 fps are required.")
        }
        let timestamp = ISO8601DateFormatter()
        if creation.timeIntervalSince1970.rounded() != creation.timeIntervalSince1970 {
            timestamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        }
        let captureItem = AVMutableMetadataItem()
        captureItem.identifier = .quickTimeMetadataCreationDate
        captureItem.value = timestamp.string(from: creation) as NSString
        captureItem.dataType = kCMMetadataBaseDataType_UTF8 as String
        self.asset = asset
        self.video = videoLayout
        self.audio = audioLayout
        self.format = format
        self.fps = fps
        self.transform = transform
        self.displaySize = displaySize
        self.duration = duration
        self.creation = creation
        self.creationMetadata = captureItem
        self.cameraMetadata = try await LunaCameraMetadata(movie: metadata, video: videoMetadata)
    }
}

private struct TrackLayout {
    let track: AVAssetTrack
    let format: CMFormatDescription
    let range: CMTimeRange
    let mapping: CMTimeMapping
    let scale: CMTimeScale

    init(_ track: AVAssetTrack) async throws {
        let (formats, range, segments, scale) = try await track.load(.formatDescriptions, .timeRange, .segments, .naturalTimeScale)
        guard formats.count == 1, let format = formats.first, scale > 0, segments.count == 1,
              let segment = segments.first, !segment.isEmpty, range.start == .zero, range.duration.isNumeric,
              range.duration > .zero, segment.timeMapping.target == range,
              segment.timeMapping.source.duration == range.duration,
              segment.timeMapping.source.start.isNumeric, segment.timeMapping.source.start >= .zero,
              track.mediaType != .video || segment.timeMapping.source.start == .zero else {
            throw MediaPreparationError.unsupported("The track is not a single continuous, zero-based playback segment.")
        }
        self.track = track
        self.format = format
        self.range = range
        self.mapping = segment.timeMapping
        self.scale = scale
    }

    func matchesTimeline(_ source: Self) -> Bool {
        range == source.range && scale == source.scale && mapping.source == source.mapping.source && mapping.target == source.mapping.target
    }
}

private struct FrameTiming: Equatable {
    let presentation: CMTime
    let decode: CMTime
    let duration: CMTime

    init(_ buffer: CMSampleBuffer) {
        self.init(CMSampleTimingInfo(duration: buffer.duration, presentationTimeStamp: buffer.presentationTimeStamp,
                                     decodeTimeStamp: buffer.decodeTimeStamp))
    }

    init(_ timing: CMSampleTimingInfo) {
        presentation = timing.presentationTimeStamp
        decode = timing.decodeTimeStamp.isValid ? timing.decodeTimeStamp : presentation
        duration = timing.duration
    }

    var valid: Bool { presentation.isNumeric && decode.isNumeric && duration.isNumeric && duration > .zero }
}

private struct VideoClock {
    let expectedEnd: CMTime
    private(set) var nextPTS = CMTime.zero
    private(set) var count = 0

    mutating func accept(_ buffer: CMSampleBuffer, format: CMFormatDescription) throws {
        let timing = FrameTiming(buffer)
        guard buffer.formatDescription == format, buffer.numSamples == 1, timing.valid,
              timing.presentation == nextPTS, timing.decode == timing.presentation else {
            throw MediaPreparationError.unsupported("Video frame \(count + 1) is reordered, discontinuous, or changes format.")
        }
        count += 1
        nextPTS = timing.presentation + timing.duration
    }

    func checkEnd() throws {
        guard count > 0, nextPTS == expectedEnd else {
            throw MediaPreparationError.validation("The video frames do not cover the complete original timeline.")
        }
    }
}

private final class CompressedTrackReader {
    let reader: AVAssetReader
    let output: AVAssetReaderTrackOutput

    init(asset: AVAsset, track: AVAssetTrack) throws {
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MediaPreparationError.processing("Cannot open a compressed track reader.") }
        reader.add(output)
        guard reader.startReading() else { throw failure }
    }

    deinit { if reader.status == .reading { reader.cancelReading() } }

    func next() throws -> CMSampleBuffer? {
        var markers = 0
        while let buffer = output.copyNextSampleBuffer() {
            // AVFoundation emits control-only edit/drain/end notifications even for a
            // single unedited segment. Only discard buffers with no media of any kind.
            if buffer.numSamples == 0, buffer.formatDescription == nil, buffer.dataBuffer == nil, buffer.imageBuffer == nil {
                markers += 1
                guard markers <= 8 else { throw MediaPreparationError.validation("Too many empty track-reader markers.") }
                continue
            }
            guard buffer.numSamples > 0, buffer.dataBuffer != nil, CMSampleBufferDataIsReady(buffer) else {
                throw MediaPreparationError.validation("The reader returned an unexpected empty or incomplete sample.")
            }
            return buffer
        }
        guard reader.status == .completed else { throw failure }
        return nil
    }

    private var failure: Error {
        reader.error ?? MediaPreparationError.processing("The MP4 track reader did not complete.")
    }
}

private func audioCodecCookie(_ format: CMFormatDescription) throws -> Data {
    var size = 0
    guard CMFormatDescriptionGetMediaType(format) == kCMMediaType_Audio,
          CMFormatDescriptionGetMediaSubType(format) == kAudioFormatMPEG4AAC,
          let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
          asbd.mSampleRate == 48_000, asbd.mChannelsPerFrame == 2, asbd.mFramesPerPacket == 1024,
          let cookie = CMAudioFormatDescriptionGetMagicCookie(format, sizeOut: &size), size > 0, size <= 4096 else {
        throw MediaPreparationError.unsupported("The audio track is not Luna's 48 kHz stereo AAC.")
    }
    return Data(bytes: cookie, count: size)
}

private struct AudioPacketCursor {
    struct Packet: Equatable {
        let bytes: Data
        let timing: FrameTiming
    }

    let reader: CompressedTrackReader
    let format: CMFormatDescription
    private var buffer: CMSampleBuffer?
    private var bytes = Data()
    private var index = 0
    private var offset = 0

    init(reader: CompressedTrackReader, format: CMFormatDescription) {
        self.reader = reader
        self.format = format
    }

    mutating func next() throws -> Packet? {
        if buffer == nil || index == buffer?.numSamples {
            guard offset == bytes.count else { throw badPacket }
            buffer = try reader.next()
            guard let buffer else { return nil }
            guard buffer.formatDescription == format else { throw badPacket }
            bytes = try compressedBytes(buffer)
            index = 0
            offset = 0
        }
        guard let buffer else { throw badPacket }
        let length = CMSampleBufferGetSampleSize(buffer, at: index)
        var timing = CMSampleTimingInfo.invalid
        try checkVT(CMSampleBufferGetSampleTimingInfo(buffer, at: index, timingInfoOut: &timing), "read AAC packet timing")
        guard length > 0, length <= bytes.count - offset, FrameTiming(timing).valid else { throw badPacket }
        let packet = Packet(bytes: Data(bytes[offset..<(offset + length)]), timing: FrameTiming(timing))
        offset += length
        index += 1
        return packet
    }

    private var badPacket: MediaPreparationError { .validation("Invalid AAC packet data or format.") }
}

private final class HardwareVideoCodec {
    private let decoder: VTDecompressionSession
    private let encoder: VTCompressionSession
    private let input: LunaVideoFormat
    private var output: LunaVideoFormat?
    private var outputDescription: CMFormatDescription?

    init(formatDescription: CMFormatDescription, input: LunaVideoFormat, fps: Float) throws {
        self.input = input
        var dec: VTDecompressionSession?
        try checkVT(VTDecompressionSessionCreate(
            allocator: nil, formatDescription: formatDescription,
            decoderSpecification: [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary,
            imageBufferAttributes: [kCVPixelBufferPixelFormatTypeKey: input.pixelFormat] as CFDictionary,
            outputCallback: nil, decompressionSessionOut: &dec
        ), "open the hardware HEVC decoder")
        guard let dec else { throw MediaPreparationError.processing("The hardware decoder is unavailable.") }
        var enc: VTCompressionSession?
        var ready = false
        defer {
            if !ready {
                VTDecompressionSessionInvalidate(dec)
                if let enc { VTCompressionSessionInvalidate(enc) }
            }
        }
        if input.isDolbyVision {
            try checkVT(VTSessionSetProperty(dec, key: kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata,
                                            value: kCFBooleanTrue), "enable decoder HDR metadata propagation")
        }
        try checkVT(VTCompressionSessionCreate(
            allocator: nil, width: input.dimensions.width, height: input.dimensions.height, codecType: kCMVideoCodecType_HEVC,
            encoderSpecification: [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true] as CFDictionary,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &enc
        ), "open the hardware HEVC encoder")
        guard let enc else { throw MediaPreparationError.processing("The hardware encoder is unavailable.") }
        var properties: [(CFString, CFTypeRef)] = [
            (kVTCompressionPropertyKey_ProfileLevel, input.encoderProfile),
            (kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse),
            (kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: input.targetAverageBitRate)),
            (kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps)),
            (kVTCompressionPropertyKey_PixelAspectRatio, [
                kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing: 1,
                kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing: 1
            ] as CFDictionary),
            (kVTCompressionPropertyKey_ColorPrimaries, input.color.primaries),
            (kVTCompressionPropertyKey_TransferFunction, input.color.transfer),
            (kVTCompressionPropertyKey_YCbCrMatrix, input.color.matrix)
        ]
        if input.isDolbyVision {
            properties.append((kVTCompressionPropertyKey_PreserveDynamicHDRMetadata, kCFBooleanTrue))
        } else if input.color == .hlg2020 {
            // The automatic mode can manufacture Dolby Vision metadata for plain HLG.
            properties.append((kVTCompressionPropertyKey_HDRMetadataInsertionMode, kVTHDRMetadataInsertionMode_None))
        }
        for (key, value) in properties {
            try checkVT(VTSessionSetProperty(enc, key: key, value: value), "set encoder property \(key)")
        }
        try checkVT(VTCompressionSessionPrepareToEncodeFrames(enc), "prepare the hardware HEVC encoder")
        decoder = dec
        encoder = enc
        ready = true
    }

    deinit {
        VTCompressionSessionInvalidate(encoder)
        VTDecompressionSessionInvalidate(decoder)
    }

    struct PendingFrame {
        fileprivate let timing: FrameTiming
        fileprivate let rpu: Data?
        fileprivate let encoded: CodecResult<CMSampleBuffer>
    }

    func submit(_ sample: CMSampleBuffer) throws -> PendingFrame {
        let timing = FrameTiming(sample)
        let rpu = try HEVCFrame(sample, format: input).rpu
        let decoded = CodecResult<CVImageBuffer>()
        try checkVT(VTDecompressionSessionDecodeFrame(decoder, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { status, flags, image, pts, duration in
            decoded.store(status, flags.contains(.frameDropped) || pts != timing.presentation || duration != timing.duration ? nil : image)
        }, "decode a hardware HEVC frame")
        // Without asynchronous or temporal-processing flags, the decoder has
        // already called its handler when DecodeFrame returns.
        let pixel = try decoded.take("decode a frame without loss")
        guard CVPixelBufferGetPixelFormatType(pixel) == input.pixelFormat,
              CVPixelBufferGetWidth(pixel) == Int(input.dimensions.width), CVPixelBufferGetHeight(pixel) == Int(input.dimensions.height),
              CVBufferCopyAttachment(pixel, kCVImageBufferTransferFunctionKey, nil) as? String == (input.color.transfer as String) else {
            throw MediaPreparationError.validation("The hardware decoder changed the transfer function, pixel format, or dimensions.")
        }
        let encoded = CodecResult<CMSampleBuffer>()
        try checkVT(VTCompressionSessionEncodeFrame(encoder, imageBuffer: pixel, presentationTimeStamp: timing.presentation,
                                                     duration: timing.duration, frameProperties: nil, infoFlagsOut: nil) { status, flags, frame in
            encoded.store(status, flags.contains(.frameDropped) ? nil : frame)
        }, "encode a hardware HEVC frame")
        return PendingFrame(timing: timing, rpu: rpu, encoded: encoded)
    }

    func finish(_ pending: PendingFrame) throws -> CMSampleBuffer {
        // Drain through this timestamp only if the oldest queued result is not
        // ready yet. This also handles the tail without waiting for more input.
        if !pending.encoded.isReady {
            try checkVT(VTCompressionSessionCompleteFrames(encoder, untilPresentationTimeStamp: pending.timing.presentation),
                        "finish hardware frame encode")
        }
        let frame = try pending.encoded.take("encode a frame without loss")
        guard FrameTiming(frame) == pending.timing, let description = frame.formatDescription else {
            throw MediaPreparationError.validation("The encoder changed frame timing or emitted no video format.")
        }
        let encodedFormat: LunaVideoFormat
        if let output {
            guard outputDescription == description else {
                throw MediaPreparationError.validation("The hardware encoder configuration changed midstream.")
            }
            encodedFormat = output
        } else {
            try Self.requireHardware(decoder, key: kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder)
            try Self.requireHardware(encoder, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder)
            encodedFormat = try LunaVideoFormat(description)
            try encodedFormat.checkAgainst(input)
            output = encodedFormat
            outputDescription = description
        }
        let encodedFrame = try HEVCFrame(frame, format: encodedFormat)
        if let rpu = pending.rpu { return try encodedFrame.restoringRPU(rpu, in: frame) }
        return frame
    }

    private static func requireHardware(_ session: VTSession, key: CFString) throws {
        var retained: Unmanaged<CFTypeRef>?
        try checkVT(VTSessionCopyProperty(session, key: key, allocator: nil, valueOut: &retained), "confirm hardware acceleration")
        let value = retained?.takeRetainedValue()
        guard value as? Bool == true else { throw MediaPreparationError.processing("VideoToolbox did not confirm hardware acceleration.") }
    }
}

/// VideoToolbox can call its output handlers on another thread. Keep one
/// synchronized result per input frame, independent of callback order.
private final class CodecResult<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: (OSStatus, Value?)?

    var isReady: Bool { lock.withLock { result != nil } }

    func store(_ status: OSStatus, _ value: Value?) {
        lock.withLock { result = (status, value) }
    }

    func take(_ operation: String) throws -> Value {
        guard let (status, value) = lock.withLock({ result }) else {
            throw MediaPreparationError.processing("VideoToolbox did not return a frame to \(operation).")
        }
        try checkVT(status, operation)
        guard let value else { throw MediaPreparationError.validation("VideoToolbox could not \(operation).") }
        return value
    }
}
