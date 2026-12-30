import CoreMedia
import Foundation

/// Inspect the unfragmented MP4 timing headers separately from AVFoundation's edited
/// playback timeline (in particular, AAC priming). Edits are limited to creation
/// fields and supported metadata in the writer-owned tail moov; media offsets never move.
struct MP4Headers {
    static let video = "vide"
    static let audio = "soun"

    struct Stamp {
        let offset: UInt64
        let width: Int
        let creation: UInt64
        let duration: CMTime
    }

    struct Track {
        let header: Stamp
        let media: Stamp
    }

    let movie: Stamp
    let tracks: [String: Track]

    init(_ url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let top = try Self.boxes(file, 0..<(try file.seekToEnd()))
        guard top.contains(where: { $0.type == "ftyp" }), top.contains(where: { $0.type == "mdat" }),
              !top.contains(where: { $0.type == "moof" }) else { throw Self.unsupportedLayout }
        let moov = try Self.only("moov", in: top)
        let children = try Self.boxes(file, moov.payload)
        guard !children.contains(where: { $0.type == "mvex" }) else { throw Self.unsupportedLayout }
        let (movie, scale) = try Self.stamp(file, Self.only("mvhd", in: children))
        var tracks: [String: Track] = [:]
        for box in children where box.type == "trak" {
            let fields = try Self.boxes(file, box.payload)
            let mdia = try Self.boxes(file, Self.only("mdia", in: fields).payload)
            let handler = try Self.prefix(file, Self.only("hdlr", in: mdia), 12)
            let kind = String(decoding: handler[8..<12], as: UTF8.self)
            guard [Self.video, Self.audio].contains(kind), tracks[kind] == nil else {
                throw Self.unsupportedLayout
            }
            let (track, _) = try Self.stamp(file, Self.only("tkhd", in: fields), movieScale: scale)
            let (media, _) = try Self.stamp(file, Self.only("mdhd", in: mdia))
            guard track.duration == media.duration else { throw Self.unsupportedLayout }
            if fields.contains(where: { $0.type == "edts" }) {
                let edits = try Self.boxes(file, Self.only("edts", in: fields).payload)
                let entry = try Self.only("elst", in: edits)
                let version = try Self.prefix(file, entry, 1)[0]
                guard version == 0 || version == 1 else { throw Self.unsupportedLayout }
                let width = version == 0 ? 4 : 8
                let bytes = try Self.prefix(file, entry, 12 + width * 2)
                guard entry.payload.upperBound - entry.payload.lowerBound == UInt64(bytes.count), bytes.uint(4, 4) == 1,
                      bytes.uint(8, width) == UInt64(track.duration.value),
                      bytes.uint(8 + width, width) == 0, bytes.uint(8 + width * 2, 4) == 0x0001_0000 else {
                    throw Self.unsupportedLayout
                }
            }
            tracks[kind] = Track(header: track, media: media)
        }
        guard tracks[Self.video] != nil, tracks.values.map(\.header.duration).max() == movie.duration else {
            throw Self.unsupportedLayout
        }
        self.movie = movie
        self.tracks = tracks
    }

    func checkTimeline(against original: Self) throws {
        guard movie.duration == original.movie.duration, tracks.keys == original.tracks.keys,
              tracks.allSatisfy({ kind, track in
                  guard let source = original.tracks[kind] else { return false }
                  return track.header.duration == source.header.duration && track.media.duration == source.media.duration
                      && track.media.duration.timescale == source.media.duration.timescale
              }) else {
            throw MediaPreparationError.validation("MP4 movie or media-header timing changed.")
        }
    }

    func restoreCreationTimes(from original: Self, at url: URL) throws {
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        var stamps: [(target: Stamp, source: Stamp)] = [(movie, original.movie)]
        for (key, track) in tracks {
            guard let old = original.tracks[key] else { throw Self.unsupportedLayout }
            stamps += [(track.header, old.header), (track.media, old.media)]
        }
        for (target, source) in stamps {
            guard target.width == 8 || source.creation <= UInt32.max else {
                throw MediaPreparationError.validation("The output MP4 cannot represent the capture time.")
            }
            let data = Data((0..<target.width).reversed().map { UInt8(truncatingIfNeeded: source.creation >> ($0 * 8)) })
            try file.seek(toOffset: target.offset)
            try file.write(contentsOf: data)
        }
        try file.synchronize()
    }

    func checkCreationTimes(against original: Self) throws {
        guard movie.creation == original.movie.creation, tracks.keys == original.tracks.keys,
              tracks.allSatisfy({ key, track in
                  track.header.creation == original.tracks[key]?.header.creation
                  && track.media.creation == original.tracks[key]?.media.creation
              }) else {
            throw MediaPreparationError.validation("MP4 creation timestamps changed.")
        }
    }

    static func writeCameraMetadata(_ tags: LunaCameraMetadata, to url: URL) throws {
        guard !tags.isEmpty else { return }
        let movieTags = LunaCameraMetadata.atom(tags.movie)
        let videoTags = LunaCameraMetadata.atom(tags.video)
        let file = try FileHandle(forUpdating: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        let top = try boxes(file, 0..<end)
        let moov = try only("moov", in: top)
        // AVAssetWriter is configured not to front-load moov. Require that layout
        // before modifying it so no sample or chunk offset can be invalidated.
        guard moov.payload.upperBound == end else { throw unsupportedLayout }
        let children = try boxes(file, moov.payload)
        guard movieTags.isEmpty || !children.contains(where: { $0.type == "meta" }) else { throw unsupportedLayout }
        var videoBox: Box?
        if !videoTags.isEmpty {
            for track in children where track.type == "trak" {
                let fields = try boxes(file, track.payload)
                let media = try boxes(file, only("mdia", in: fields).payload)
                let handler = try prefix(file, only("hdlr", in: media), 12)
                guard String(decoding: handler[8..<12], as: UTF8.self) == video else { continue }
                guard videoBox == nil, !fields.contains(where: { $0.type == "meta" }) else { throw unsupportedLayout }
                videoBox = track
            }
            guard let videoBox else { throw unsupportedLayout }
            let insertAt = videoBox.payload.upperBound
            // Move only the moov suffix, backwards in bounded blocks. The video
            // trak's starting offset and the moov's own starting offset stay fixed.
            var next = end
            while next > insertAt {
                try Task.checkCancellation()
                let count = min(next - insertAt, 1 << 20)
                let start = next - count
                try file.seek(toOffset: start)
                guard let bytes = try file.read(upToCount: Int(count)), bytes.count == Int(count) else { throw unsupportedLayout }
                try file.seek(toOffset: start + UInt64(videoTags.count))
                try file.write(contentsOf: bytes)
                next = start
            }
            try file.seek(toOffset: insertAt)
            try file.write(contentsOf: videoTags)
            try grow(videoBox, by: videoTags.count, in: file)
        }
        try file.seek(toOffset: end + UInt64(videoTags.count))
        try file.write(contentsOf: movieTags)
        try grow(moov, by: videoTags.count + movieTags.count, in: file)
        try file.synchronize()
    }

    private struct Box {
        let type: String
        let offset: UInt64
        let payload: Range<UInt64>
        let hasExtendedSize: Bool
        let extendsToEnd: Bool
    }

    private static func grow(_ box: Box, by bytes: Int, in file: FileHandle) throws {
        guard !box.extendsToEnd else { throw unsupportedLayout }
        let size = box.payload.upperBound - box.offset + UInt64(bytes)
        if box.hasExtendedSize {
            var value = size.bigEndian
            try file.seek(toOffset: box.offset + 8)
            try file.write(contentsOf: withUnsafeBytes(of: &value) { Data($0) })
        } else {
            guard let newSize = UInt32(exactly: size) else { throw unsupportedLayout }
            var value = newSize.bigEndian
            try file.seek(toOffset: box.offset)
            try file.write(contentsOf: withUnsafeBytes(of: &value) { Data($0) })
        }
    }

    private static var unsupportedLayout: MediaPreparationError {
        .unsupported("This MP4 has an unverified track, edit, or timing-header layout.")
    }

    private static func boxes(_ file: FileHandle, _ range: Range<UInt64>) throws -> [Box] {
        var offset = range.lowerBound
        var result: [Box] = []
        while offset < range.upperBound {
            let remaining = range.upperBound - offset
            guard remaining >= 8, result.count < 512 else { throw unsupportedLayout }
            try file.seek(toOffset: offset)
            guard let first = try file.read(upToCount: 8), first.count == 8 else { throw unsupportedLayout }
            let type = String(decoding: first[4..<8], as: UTF8.self)
            var size = first.uint(0, 4)
            let hasExtendedSize = size == 1
            let extendsToEnd = size == 0
            var header: UInt64 = 8
            if hasExtendedSize {
                guard remaining >= 16, let extended = try file.read(upToCount: 8), extended.count == 8 else {
                    throw unsupportedLayout
                }
                size = extended.uint(0, 8)
                header = 16
            } else if extendsToEnd {
                size = remaining
            }
            guard size >= header, size <= remaining else { throw unsupportedLayout }
            result.append(Box(type: type, offset: offset, payload: (offset + header)..<(offset + size),
                              hasExtendedSize: hasExtendedSize, extendsToEnd: extendsToEnd))
            offset += size
        }
        return result
    }

    private static func only(_ type: String, in boxes: [Box]) throws -> Box {
        let matches = boxes.filter { $0.type == type }
        guard matches.count == 1, let match = matches.first else { throw unsupportedLayout }
        return match
    }

    private static func prefix(_ file: FileHandle, _ box: Box, _ length: Int) throws -> Data {
        guard UInt64(length) <= box.payload.upperBound - box.payload.lowerBound else { throw unsupportedLayout }
        try file.seek(toOffset: box.payload.lowerBound)
        guard let bytes = try file.read(upToCount: length), bytes.count == length else { throw unsupportedLayout }
        return bytes
    }

    private static func stamp(_ file: FileHandle, _ box: Box, movieScale: Int32? = nil) throws -> (Stamp, Int32) {
        let version = try prefix(file, box, 1)[0]
        guard version == 0 || version == 1 else { throw unsupportedLayout }
        let width = version == 0 ? 4 : 8
        let durationOffset = (movieScale == nil ? 8 : 12) + 2 * width
        let bytes = try prefix(file, box, durationOffset + width)
        let scale = movieScale ?? Int32(clamping: bytes.uint(durationOffset - 4, 4))
        let duration = bytes.uint(durationOffset, width)
        guard scale > 0, scale < Int32.max, let value = Int64(exactly: duration), value > 0 else { throw unsupportedLayout }
        return (Stamp(offset: box.payload.lowerBound + 4, width: width, creation: bytes.uint(4, width),
                      duration: CMTime(value: value, timescale: scale)), scale)
    }
}

private extension Data {
    func uint(_ offset: Int, _ length: Int) -> UInt64 {
        self[offset..<(offset + length)].reduce(0) { ($0 << 8) | UInt64($1) }
    }
}
