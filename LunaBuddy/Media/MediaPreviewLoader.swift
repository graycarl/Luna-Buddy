import AVFoundation
import Foundation
import ImageIO
import Synchronization

struct MediaPreviewSource: Hashable, Sendable {
    let scanID: UUID
    let volume: LunaVolume
    let item: ScannedMedia
}

struct MediaPreviewLoader: Sendable {
    let device: DeviceService

    @concurrent func validate(_ source: MediaPreviewSource) async throws {
        _ = try previewURL(source)
    }

    @concurrent func validateVolume(_ volume: LunaVolume) async throws {
        try Task.checkCancellation()
        try device.checkPreviewVolume(volume)
    }

    @concurrent func photo(_ source: MediaPreviewSource, maxPixelSize: Int) async throws -> CGImage {
        try Task.checkCancellation()
        let url = try device.url(for: source.item.source, on: source.volume)
        return try decodePhoto(at: url, source: source, maxPixelSize: maxPixelSize)
    }

    private func decodePhoto(at url: URL, source: MediaPreviewSource, maxPixelSize: Int) throws -> CGImage {
        guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
                  kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw PreviewError.unreadablePhoto }
        _ = try previewURL(source)
        return image
    }

    @concurrent func video(_ source: MediaPreviewSource) async throws -> AVURLAsset {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: try device.url(for: source.item.source, on: source.volume))
        guard try await asset.load(.isPlayable) else { throw PreviewError.unplayableVideo }
        _ = try previewURL(source)
        return asset
    }

    @concurrent fileprivate func thumbnail(_ source: MediaPreviewSource) async throws -> CGImage {
        let url = try previewURL(source)
        switch source.item.kind {
        case .photo:
            return try decodePhoto(at: url, source: source, maxPixelSize: 128)
        case .video:
            let image = try await VideoCover(asset: AVURLAsset(url: url)).image()
            _ = try previewURL(source)
            return image
        }
    }

    private func previewURL(_ source: MediaPreviewSource) throws -> URL {
        try Task.checkCancellation()
        return try device.previewURL(for: source.item.source, on: source.volume)
    }
}

/// Owns all device preview work for one window, including the focused player's lifetime.
@MainActor
final class MediaPreviewReads {
    private var reads: [UUID: Task<Void, Never>] = [:]
    private var paused = false
    private var drained: AsyncStream<Void>.Continuation?

    func perform(_ operation: @escaping @MainActor () async -> Void) async {
        guard !paused, !Task.isCancelled else { return }
        let id = UUID()
        let task = Task {
            if !Task.isCancelled { await operation() }
            reads.removeValue(forKey: id)
            if reads.isEmpty { drained?.yield(()) }
        }
        reads[id] = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Prevent new work until the eject request finishes, even when draining times out.
    func pauseAndDrain(timeout: Duration = .seconds(3)) async -> Bool {
        precondition(!paused)
        paused = true
        guard !reads.isEmpty else { return true }
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        drained = continuation
        for task in reads.values { task.cancel() }
        let deadline = Task {
            do { try await Task.sleep(for: timeout) } catch { return }
            continuation.finish()
        }
        defer {
            deadline.cancel()
            continuation.finish()
            drained = nil
        }
        var iterator = stream.makeAsyncIterator()
        return await iterator.next(isolation: MainActor.shared) != nil
    }

    func resume() { paused = false }
}

/// Serializes submitting and cancelling the single AVFoundation frame request.
private final class VideoCover: Sendable {
    private struct State {
        let generator: AVAssetImageGenerator
        var cancelled = false
    }
    private let state: Mutex<State>

    init(asset: AVURLAsset) {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 128, height: 128)
        state = Mutex(State(generator: generator))
    }

    func image() async throws -> CGImage {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.withLock { state in
                    guard !state.cancelled else { return continuation.resume(throwing: CancellationError()) }
                    state.generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: .zero)]) { _, image, _, _, error in
                        if let image { continuation.resume(returning: image) }
                        else { continuation.resume(throwing: error ?? PreviewError.unplayableVideo) }
                    }
                }
            }
        } onCancel: {
            state.withLock { state in
                state.cancelled = true
                state.generator.cancelAllCGImageGeneration()
            }
        }
    }
}

/// Visible rows can request covers together; keep camera reads and decoders bounded.
actor MediaThumbnailQueue {
    static let shared = MediaThumbnailQueue()
    private let limit = 2
    private var active = 0
    private var waiting: [UUID: CheckedContinuation<Void, any Error>] = [:]
    private var order: [UUID] = []

    func image(for source: MediaPreviewSource, using loader: MediaPreviewLoader) async throws -> CGImage {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await loader.thumbnail(source)
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if active < limit {
            active += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiting[id] = continuation
                    order.append(id)
                }
            }
        } onCancel: {
            Task { await self.cancel(id) }
        }
    }

    private func release() {
        if order.isEmpty {
            active -= 1
        } else {
            waiting.removeValue(forKey: order.removeFirst())?.resume()
        }
    }

    private func cancel(_ id: UUID) {
        guard let continuation = waiting.removeValue(forKey: id) else { return }
        order.removeAll { $0 == id }
        continuation.resume(throwing: CancellationError())
    }
}

enum PreviewError: LocalizedError {
    case unreadablePhoto, unplayableVideo

    var errorDescription: String? {
        switch self {
        case .unreadablePhoto: "无法读取这张照片。"
        case .unplayableVideo: "系统播放器无法播放这段原片。"
        }
    }
}
