import Darwin
import Foundation

struct MediaPreparer: Sendable {
    /// Writes a verified staging file. The caller owns source identity and final promotion.
    @concurrent
    func prepare(
        kind: MediaKind, source: URL, destination: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        guard source.isFileURL, destination.isFileURL, !destination.pathExtension.isEmpty else {
            throw MediaPreparationError.unsupported("Preparation requires local files with a destination extension.")
        }
        try Task.checkCancellation()
        let directory = destination.deletingLastPathComponent()
            .appendingPathComponent(".luna-media-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw mediaPOSIXError() }
        defer { try? FileManager.default.removeItem(at: directory) }
        let staged = directory.appendingPathComponent("prepared").appendingPathExtension(destination.pathExtension)
        progress(0)
        switch kind {
        case .photo:
            try Self.copyPhoto(source, to: staged, progress: progress)
        case .video:
            try await LunaVideo.prepare(source: source, output: staged, progress: progress)
        }
        try Task.checkCancellation()
        // The caller's temporary destination must not already exist, including symlinks.
        guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw mediaPOSIXError()
        }
        progress(1)
    }

    private static func copyPhoto(
        _ source: URL, to output: URL, progress: @escaping @Sendable (Double) -> Void
    ) throws {
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let size = try input.seekToEnd()
        try input.seek(toOffset: 0)
        guard size > 0 else { throw MediaPreparationError.unsupported("The photo is empty.") }
        let fd = open(output.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw mediaPOSIXError() }
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? writer.close() }
        var copied: UInt64 = 0
        let blockSize = 1 << 20
        while let bytes = try input.read(upToCount: blockSize), !bytes.isEmpty {
            try Task.checkCancellation()
            try writer.write(contentsOf: bytes)
            copied += UInt64(bytes.count)
            guard copied <= size else { throw MediaPreparationError.validation("The photo length changed during copying.") }
            progress(0.49 * Double(copied) / Double(size))
        }
        guard copied == size else { throw MediaPreparationError.validation("The photo copy is incomplete.") }
        try writer.synchronize()
        try writer.close()
        try input.seek(toOffset: 0)
        let copy = try FileHandle(forReadingFrom: output)
        defer { try? copy.close() }
        var compared: UInt64 = 0
        while compared < size {
            try Task.checkCancellation()
            let count = Int(min(UInt64(blockSize), size - compared))
            let original = try input.read(upToCount: count)
            let staged = try copy.read(upToCount: count)
            guard original?.count == count, original == staged else {
                throw MediaPreparationError.validation("The staged photo is not byte-identical to the source.")
            }
            compared += UInt64(count)
            progress(0.49 + 0.50 * Double(compared) / Double(size))
        }
        guard try input.read(upToCount: 1)?.isEmpty != false, try copy.read(upToCount: 1)?.isEmpty != false else {
            throw MediaPreparationError.validation("The staged photo and source lengths do not match.")
        }
    }
}

enum MediaPreparationError: LocalizedError {
    case unsupported(String)
    case validation(String)
    case processing(String)

    var errorDescription: String? {
        switch self {
        case let .unsupported(reason): "Unsupported media: \(reason)"
        case let .validation(reason): "Media verification failed: \(reason)"
        case let .processing(reason): "Media preparation failed: \(reason)"
        }
    }
}

private func mediaPOSIXError() -> POSIXError {
    POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
}
