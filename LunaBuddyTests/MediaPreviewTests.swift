import AVKit
import ImageIO
import SwiftUI
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import LunaBuddy

@Suite("Read-only selection preview")
struct MediaPreviewTests {
    @Test @MainActor func browsingDoesNotChooseFilesOrStartABatch() async throws {
        let fixture = try PreviewFixture()
        try fixture.writePhoto("IMG_001.jpg")
        try fixture.writePhoto("IMG_002.jpg")
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)
        let items = try #require(model.report?.candidates)
        try #require(items.count == 2)
        #expect(model.previewed == nil)
        #expect(model.selection.isEmpty)

        model.inspect(items[0])
        let oldPreview = try #require(model.previewed)
        model.selection = [items[0].id]
        model.inspect(items[1])
        #expect(model.previewed?.item == items[1])
        #expect(model.previewed != oldPreview)
        #expect(model.chosen == [items[0]])
        model.review()
        #expect(model.step == .prepare)
        #expect(model.previewed == nil)
        #expect(fixture.engine.store.snapshot().batches.isEmpty)

        model.backToScan()
        model.scan()
        try await waitForScan(model)
        model.inspect(items[0])
        #expect(model.previewed?.scanID != oldPreview.scanID)
        #expect(model.chosen == [items[0]])
    }

    @Test @MainActor func unmountBlocksContinuingAndRescanFollowsTheSameCameraToItsNewPath() async throws {
        let fixture = try PreviewFixture()
        try fixture.writePhoto("IMG_001.jpg")
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)
        let item = try #require(model.report?.candidates.first)
        model.selection = [item.id]
        model.inspect(item)
        model.previewVolumeDidUnmount(at: fixture.root)
        #expect(model.previewed?.item == item)
        model.previewVolumeDidUnmount(at: fixture.volume.root)
        #expect(model.previewVolumeUnavailable)
        #expect(model.previewed == nil)
        #expect(model.previewSource(for: item) == nil)
        #expect(model.chosen == [item])
        #expect(!model.canReviewSelection)
        model.review()
        model.prepare()
        #expect(model.step == .scan)
        #expect(fixture.engine.store.snapshot().batches.isEmpty)

        let remounted = try fixture.remount()
        model.scan()
        try await waitForScan(model)
        #expect(model.volume == remounted)
        #expect(!model.previewVolumeUnavailable)
        #expect(model.chosen == [item])
        #expect(model.canReviewSelection)
        model.inspect(item)
        #expect(model.previewed?.volume == remounted)
    }

    @Test @MainActor func unplugBeforeTheQueuedPreparationCannotCreateABatch() async throws {
        let fixture = try PreviewFixture()
        try fixture.writePhoto("IMG_001.jpg")
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)
        model.selection = [try #require(model.report?.candidates.first).id]
        model.review()
        #expect(model.step == .prepare)
        model.prepare()
        model.previewVolumeDidUnmount(at: fixture.volume.root)
        try await waitForScan(model)
        #expect(model.step == .scan)
        #expect(fixture.engine.store.snapshot().batches.isEmpty)
    }

    @Test @MainActor func rescanBlocksContinuingIfTheVolumeDisappearsDuringScan() async throws {
        let fixture = try PreviewFixture()
        try fixture.writePhoto("IMG_001.jpg")
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)
        let item = try #require(model.report?.candidates.first)
        model.selection = [item.id]
        fixture.disconnectAfterNextLookup()
        model.scan()
        try await waitForScan(model)
        #expect(model.previewVolumeUnavailable)
        #expect(!model.canReviewSelection)
        #expect(model.chosen == [item])
    }

    @Test @MainActor func failedRescanDoesNotReleaseTheOldReportForPreparation() async throws {
        let fixture = try PreviewFixture()
        try fixture.writePhoto("IMG_001.jpg")
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)
        let item = try #require(model.report?.candidates.first)
        model.selection = [item.id]
        fixture.disconnectAfterNextLookup(failure: .system("open directory", "Camera01", ENOENT))
        model.scan()
        try await waitForIdle(model)
        #expect(model.error != nil)
        #expect(model.needsRescan)
        #expect(!model.canReviewSelection)
        #expect(model.previewSource(for: item) == nil)
        #expect(model.chosen == [item])
    }

    @Test @MainActor func rescanDoesNotChooseAReplacementWithTheSameName() async throws {
        let fixture = try PreviewFixture()
        try fixture.writePhoto("IMG_001.jpg")
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)
        let item = try #require(model.report?.candidates.first)
        model.selection = [item.id]
        try Data("replacement".utf8).write(to: fixture.url("IMG_001.jpg"))
        model.scan()
        try await waitForScan(model)
        #expect(model.report?.candidates.first?.id == item.id)
        #expect(model.chosen.isEmpty)
    }

    @Test func photoAppliesOrientationAndThumbnailDoesNotWriteOriginal() async throws {
        let fixture = try PreviewFixture()
        try fixture.writePhoto("IMG_001.jpg")
        let file = fixture.url("IMG_001.jpg")
        let original = try Data(contentsOf: file)
        let source = try fixture.source("IMG_001.jpg")
        let image = try await fixture.loader.photo(source, maxPixelSize: 80)
        #expect(image.width == 40 && image.height == 80)
        let thumb = try await MediaThumbnailQueue().image(for: source, using: fixture.loader)
        #expect(thumb.width == 64 && thumb.height == 128)
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func invalidDeviceFileAndCancellationCannotProduceAPreview() async throws {
        let fixture = try PreviewFixture()
        let file = fixture.url("IMG_001.jpg")
        try Data("not a photo".utf8).write(to: file)
        let source = try fixture.source("IMG_001.jpg")
        await #expect(throws: PreviewError.self) { try await fixture.loader.photo(source, maxPixelSize: 256) }

        let noDevice = MediaPreviewLoader(device: DeviceService(volumeLookup: { [] }))
        await #expect(throws: DeviceError.self) { try await noDevice.validate(source) }
        try Data("modified original".utf8).write(to: file)
        await #expect(throws: DeviceError.self) { try await fixture.loader.validate(source) }
        try FileManager.default.removeItem(at: file)
        await #expect(throws: DeviceError.self) { try await fixture.loader.validate(source) }

        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await MediaThumbnailQueue().image(for: source, using: fixture.loader)
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func videoLoadsTheOriginalAndMakesACoverWithoutReadingTheProxy() async throws {
        let fixture = try PreviewFixture()
        let file = fixture.url("VID_001.mp4")
        try await writeVideo(to: file)
        try Data("not playable".utf8).write(to: fixture.url("LRV_001.lrv"))
        let source = try fixture.source("VID_001.mp4")
        #expect(source.item.proxy != nil)
        let asset = try await fixture.loader.video(source)
        #expect(asset.url.standardizedFileURL == file.standardizedFileURL)
        let cover = try await MediaThumbnailQueue().image(for: source, using: fixture.loader)
        #expect(cover.width == 64 && cover.height == 48)
    }

    @Test @MainActor func selectingVideoMountsAPausedNativePlayerAndSwitchingDetachesIt() async throws {
        let fixture = try PreviewFixture()
        try fixture.writePhoto("IMG_001.jpg")
        let video = fixture.url("VID_001.mp4")
        try await writeVideo(to: video)
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)
        let items = try #require(model.report?.candidates)
        let photoItem = try #require(items.first { $0.kind == .photo })
        let videoItem = try #require(items.first { $0.kind == .video })

        let host = NSHostingView(rootView: BuddyWindow(model: model))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 990, height: 690),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        model.inspect(videoItem)
        let deadline = ContinuousClock.now + .seconds(5)
        while firstPlayerView(in: host) == nil, ContinuousClock.now < deadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        let native = try #require(firstPlayerView(in: host))
        let player = try #require(native.player)
        let asset = try #require(player.currentItem?.asset as? AVURLAsset)
        #expect(asset.url.standardizedFileURL == video.standardizedFileURL)
        #expect(native.controlsStyle == .inline)
        #expect(player.rate == 0)
        #expect(model.selection.isEmpty)

        model.inspect(photoItem)
        let switchDeadline = ContinuousClock.now + .seconds(5)
        while native.player != nil || player.currentItem != nil, ContinuousClock.now < switchDeadline {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(native.player == nil)
        #expect(player.currentItem == nil)
    }

    @MainActor private func firstPlayerView(in view: NSView) -> AVPlayerView? {
        (view as? AVPlayerView) ?? view.subviews.lazy.compactMap { firstPlayerView(in: $0) }.first
    }

    @MainActor private func waitForScan(_ model: BuddyModel) async throws {
        try await waitForIdle(model)
        try #require(model.error == nil)
    }

    @MainActor private func waitForIdle(_ model: BuddyModel) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while model.busy, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(!model.busy)
    }

    private func writeVideo(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48
        ])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        try #require(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var buffer: CVPixelBuffer?
        try #require(CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess)
        let frame = try #require(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        if let pixels = CVPixelBufferGetBaseAddress(frame) { memset(pixels, 0x80, CVPixelBufferGetDataSize(frame)) }
        CVPixelBufferUnlockBaseAddress(frame, [])
        let deadline = ContinuousClock.now + .seconds(5)
        while !input.isReadyForMoreMediaData, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(input.isReadyForMoreMediaData)
        try #require(frames.append(frame, withPresentationTime: .zero))
        writer.endSession(atSourceTime: CMTime(value: 1, timescale: 30))
        input.markAsFinished()
        await writer.finishWriting()
        try #require(writer.status == .completed)
    }
}

private final class PreviewFixture: Sendable {
    let root: URL
    let volume: LunaVolume
    let engine: WorkflowEngine
    private let mounted: Mounts

    private final class Mounts: Sendable {
        let state: Mutex<(volumes: [LunaVolume], remaining: Int?, failure: DeviceError?)>
        init(_ volume: LunaVolume) { state = Mutex(([volume], nil, nil)) }

        func lookup() throws -> [LunaVolume] {
            try state.withLock { state in
                if let remaining = state.remaining {
                    guard remaining > 0 else {
                        if let failure = state.failure { throw failure }
                        return []
                    }
                    state.remaining = remaining - 1
                }
                return state.volumes
            }
        }
    }

    init() throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        root = project.appendingPathComponent(".build/preview-tests/\(UUID().uuidString)", isDirectory: true)
        let mount = root.appendingPathComponent("CameraMount", isDirectory: true)
        try FileManager.default.createDirectory(at: mount.appendingPathComponent(DeviceService.cameraPath, isDirectory: true),
                                                 withIntermediateDirectories: true)
        let volume = LunaVolume(id: "preview-fixture", root: mount, name: "Fixture Luna")
        self.volume = volume
        let mounted = Mounts(volume)
        self.mounted = mounted
        engine = WorkflowEngine(store: try LedgerStore(root: root.appendingPathComponent("State")),
                                device: DeviceService(volumeLookup: mounted.lookup))
    }

    func remount() throws -> LunaVolume {
        let moved = root.appendingPathComponent("CameraMount-2", isDirectory: true)
        try FileManager.default.moveItem(at: volume.root, to: moved)
        let current = LunaVolume(id: volume.id, root: moved, name: volume.name)
        mounted.state.withLock { $0 = ([current], nil, nil) }
        return current
    }

    func disconnectAfterNextLookup(failure: DeviceError? = nil) {
        mounted.state.withLock {
            $0.remaining = 1
            $0.failure = failure
        }
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    var loader: MediaPreviewLoader { MediaPreviewLoader(device: engine.device) }

    func url(_ name: String) -> URL {
        volume.root.appendingPathComponent(DeviceService.cameraPath, isDirectory: true).appendingPathComponent(name)
    }

    func source(_ name: String) throws -> MediaPreviewSource {
        let scan = try engine.device.scan(volume)
        return MediaPreviewSource(scanID: UUID(), volume: volume, item: try #require(scan.media.first { $0.source.name == name }))
    }

    func writePhoto(_ name: String) throws {
        let context = try #require(CGContext(data: nil, width: 160, height: 80, bitsPerComponent: 8, bytesPerRow: 0,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(red: 0.2, green: 0.4, blue: 0.7, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 160, height: 80))
        let image = try #require(context.makeImage())
        let destination = try #require(CGImageDestinationCreateWithURL(url(name) as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: 6] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
    }
}
