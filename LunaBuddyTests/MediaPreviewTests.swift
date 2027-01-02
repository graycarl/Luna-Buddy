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

    @Test @MainActor func ejectIsExclusiveAndOnlyRemovesTheSelectedDevice() async throws {
        let unmount = EjectUnmountNotification()
        let fixture = try PreviewFixture(beforeEject: { await unmount.send() })
        try fixture.writePhoto("IMG_001.jpg")
        let other = try PreviewFixture()
        let otherVolume = LunaVolume(id: "other-luna", root: other.volume.root, name: fixture.volume.name)
        fixture.setMounts([fixture.volume, otherVolume])
        let model = BuddyModel(engine: fixture.engine)
        unmount.model = model
        model.connect(fixture.volume)
        #expect(!model.canEjectDevice)
        model.ejectDevice()
        try await waitForScan(model)
        let item = try #require(model.report?.candidates.first)
        model.selection = [item.id]
        model.inspect(item)
        #expect(fixture.ejectRequests.isEmpty)
        #expect(model.canEjectDevice)

        model.ejectDevice()
        model.ejectDevice()
        #expect(model.notice == nil)
        try await waitForIdle(model)
        model.volumeDidUnmount(at: fixture.volume.root) // And can be repeated after the reply.
        #expect(fixture.ejectRequests == [fixture.volume])
        #expect(model.volumes == [otherVolume])
        #expect(model.step == .device)
        #expect(model.report == nil && model.previewed == nil && model.selection.isEmpty)
        #expect(model.notice?.contains("可以拔下 USB") == true)
        #expect(FileManager.default.fileExists(atPath: fixture.url("IMG_001.jpg").path))
        #expect(fixture.engine.store.snapshot().batches.isEmpty)
    }

    @Test(arguments: [false, true]) @MainActor func occupiedDeviceKeepsSelectionUnlessItUnmounted(unmounted: Bool) async throws {
        let unmount = EjectUnmountNotification()
        let fixture = try PreviewFixture(eject: .busy, beforeEject: { if unmounted { await unmount.send() } })
        try fixture.writePhoto("IMG_001.jpg")
        let model = BuddyModel(engine: fixture.engine)
        unmount.model = model
        model.connect(fixture.volume)
        try await waitForScan(model)
        let item = try #require(model.report?.candidates.first)
        model.inspect(item)
        model.selection = [item.id]
        model.ejectDevice()
        try await waitForIdle(model)
        #expect(fixture.ejectRequests == [fixture.volume])
        // Even if the mount lookup still reports the old volume, the notification invalidates it.
        if unmounted {
            #expect(model.volume == nil && model.chosen.isEmpty && !model.canEjectDevice)
            #expect(model.error == DeviceEjectError.targetChanged.localizedDescription)
        } else {
            #expect(model.volume == fixture.volume && model.chosen == [item])
            #expect(model.canEjectDevice)
            #expect(model.error == DeviceEjectError.busy.localizedDescription)
        }
        #expect(model.previewed == nil && model.notice == nil)
    }

    @Test(arguments: [false, true]) @MainActor func unverifiedUnplugNeverSaysItIsSafeToUnplug(diskEjected: Bool) async throws {
        let fixture = try PreviewFixture(eject: diskEjected ? .unplugUnverified : .partial)
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)
        model.ejectDevice()
        try await waitForIdle(model)
        #expect(fixture.ejectRequests == [fixture.volume])
        #expect(model.step == .device && !model.canEjectDevice)
        let expected: DeviceEjectError = diskEjected ? .ejectedButUnplugUnverified("test") : .unmountedButNotEjected("test")
        #expect(model.error == expected.localizedDescription)
        #expect(model.notice == nil)
    }

    @Test @MainActor func unmountBeforeSubmissionCancelsEjectWithoutTouchingTheDisk() async throws {
        let fixture = try PreviewFixture()
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)
        model.ejectDevice()
        model.volumeDidUnmount(at: fixture.volume.root)
        try await waitForIdle(model)
        #expect(fixture.ejectRequests.isEmpty)
        #expect(model.step == .device && model.notice == nil)
    }

    @Test func unmountDuringDevicePreflightInvalidatesThePendingSubmission() async throws {
        let fixture = try PreviewFixture()
        let request = DeviceEjectRequest()
        let device = DeviceService(volumeLookup: {
            request.invalidateBeforeUnmount()
            return [fixture.volume]
        }, eject: { _ in Issue.record("An invalidated eject request reached submission") })
        await #expect(throws: DeviceEjectError.self) { try await device.eject(fixture.volume, request: request) }
    }

    @Test(arguments: [false, true]) @MainActor func staleMountCannotEjectANewConnection(sameCamera: Bool) async throws {
        let fixture = try PreviewFixture()
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)
        let newID = sameCamera ? fixture.volume.id : "replacement"
        fixture.setMounts([LunaVolume(id: newID, root: fixture.volume.root, name: fixture.volume.name, mountIdentity: 2)])
        model.ejectDevice()
        try await waitForIdle(model)
        #expect(fixture.ejectRequests.isEmpty)
        #expect(model.step == .device && model.notice == nil)
        #expect(model.error == DeviceEjectError.targetChanged.localizedDescription)
    }

    @Test @MainActor func ejectKeepsPreparedWorkAndOnlyTheMatchingLunaReconnects() async throws {
        let fixture = try PreviewFixture()
        try fixture.writePhoto("IMG_001.jpg")
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)
        model.selection = [try #require(model.report?.candidates.first).id]
        model.review()
        model.prepare()
        try await waitForIdle(model)
        let batch = try #require(model.batch)
        let prepared = try #require(batch.items.first)
        #expect(prepared.phase == .prepared)
        let staged = try fixture.engine.store.stagingFile(batch.id, prepared)
        let bytes = try Data(contentsOf: staged)
        #expect(model.step == .photos)
        model.ejectDevice()
        try await waitForIdle(model)
        #expect(!model.connectedToBatch && model.step == .photos)
        #expect(model.stagedCount == 1)
        #expect(model.batch?.id == batch.id && model.batch?.closed == false)
        #expect(try Data(contentsOf: staged) == bytes)

        let remounted = try fixture.remount()
        fixture.setMounts([LunaVolume(id: "wrong-device", root: remounted.root, name: remounted.name)])
        model.refreshDevices()
        try await waitForScan(model)
        #expect(!model.connectedToBatch)
        fixture.setMounts([remounted])
        model.refreshDevices()
        try await waitForScan(model)
        #expect(model.connectedToBatch && model.volume == remounted)
        model.close()
        #expect(model.batch == nil)
        #expect(fixture.ejectRequests == [fixture.volume])
    }

    @Test @MainActor func drainTimeoutDoesNotForgetAnUnfinishedReadOrAdmitNewWork() async throws {
        let reads = MediaPreviewReads()
        var finishRead: CheckedContinuation<Void, Never>?
        let reading = Task { await reads.perform { await withCheckedContinuation { finishRead = $0 } } }
        defer { finishRead?.resume() }
        try await waitUntil { finishRead != nil }
        #expect(!(await reads.pauseAndDrain(timeout: .zero)))
        var entered = false
        await reads.perform { entered = true }
        #expect(!entered)
        reads.resume()
        #expect(!(await reads.pauseAndDrain(timeout: .zero)))
        reads.resume()
        finishRead?.resume()
        finishRead = nil
        await reading.value
        #expect(await reads.pauseAndDrain(timeout: .zero))
        reads.resume()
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

    @Test @MainActor func ejectReleasesOriginalPlayerItemBeforeSubmittingSystemRequest() async throws {
        let probe = PlayerEjectProbe()
        let fixture = try PreviewFixture(beforeEject: { await probe.recordEject() })
        try await writeVideo(to: fixture.url("VID_001.mp4"))
        let model = BuddyModel(engine: fixture.engine)
        model.connect(fixture.volume)
        try await waitForScan(model)

        let host = NSHostingView(rootView: BuddyWindow(model: model))
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 990, height: 690),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        model.inspect(try #require(model.report?.candidates.first))
        try await waitUntil {
            host.layoutSubtreeIfNeeded()
            return firstPlayerView(in: host)?.player?.currentItem != nil
        }
        let player = try #require(firstPlayerView(in: host)?.player)
        probe.player = player
        player.play()
        model.ejectDevice()
        try await waitForIdle(model)
        #expect(probe.releasedBeforeEject)
        #expect(model.notice?.contains("可以拔下 USB") == true)
    }

    @MainActor private final class EjectUnmountNotification {
        weak var model: BuddyModel?
        func send() {
            if let model, let root = model.volume?.root { model.volumeDidUnmount(at: root) }
        }
    }

    @MainActor private final class PlayerEjectProbe {
        var player: AVPlayer?
        private(set) var releasedBeforeEject = false
        func recordEject() {
            if let player { releasedBeforeEject = player.currentItem == nil && player.rate == 0 }
        }
    }

    @MainActor private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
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
    enum EjectOutcome: Sendable { case success, busy, partial, unplugUnverified }

    let root: URL
    let volume: LunaVolume
    let engine: WorkflowEngine
    private let mounted: Mounts

    private final class Mounts: Sendable {
        let requests = Mutex<[LunaVolume]>([])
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

    init(eject: EjectOutcome = .success, beforeEject: @escaping @Sendable () async -> Void = {}) throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        root = project.appendingPathComponent(".build/preview-tests/\(UUID().uuidString)", isDirectory: true)
        let mount = root.appendingPathComponent("CameraMount", isDirectory: true)
        try FileManager.default.createDirectory(at: mount.appendingPathComponent(DeviceService.cameraPath, isDirectory: true),
                                                 withIntermediateDirectories: true)
        let volume = LunaVolume(id: "preview-fixture", root: mount, name: "Fixture Luna", mountIdentity: 1)
        self.volume = volume
        let mounted = Mounts(volume)
        self.mounted = mounted
        let device = DeviceService(volumeLookup: mounted.lookup, eject: { target in
            mounted.requests.withLock { $0.append(target) }
            await beforeEject()
            if eject == .busy { throw DeviceEjectError.busy }
            mounted.state.withLock { $0.volumes.removeAll { $0 == target } }
            if eject == .partial { throw DeviceEjectError.unmountedButNotEjected("test") }
            if eject == .unplugUnverified { throw DeviceEjectError.ejectedButUnplugUnverified("test") }
        })
        engine = WorkflowEngine(store: try LedgerStore(root: root.appendingPathComponent("State")), device: device)
    }

    var ejectRequests: [LunaVolume] { mounted.requests.withLock { $0 } }

    func setMounts(_ volumes: [LunaVolume]) { mounted.state.withLock { $0 = (volumes, nil, nil) } }

    func remount() throws -> LunaVolume {
        let moved = root.appendingPathComponent("CameraMount-2", isDirectory: true)
        try FileManager.default.moveItem(at: volume.root, to: moved)
        let current = LunaVolume(id: volume.id, root: moved, name: volume.name, mountIdentity: 2)
        setMounts([current])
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
