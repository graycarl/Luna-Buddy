import Foundation
import Synchronization
import Testing
@testable import LunaBuddy

@Suite("Five-step workflow")
struct WorkflowTests {
    @Test func refusesAnotherLiveWriterToTheSameJournal() throws {
        let fixture = try Fixture()
        let ledgerRoot = fixture.root.appendingPathComponent("exclusive")
        do {
            let writer = try LedgerStore(root: ledgerRoot, exclusive: true)
            withExtendedLifetime(writer) { () -> Void in
                #expect(throws: WorkflowError.self) { try LedgerStore(root: ledgerRoot, exclusive: true) }
            }
        }
        _ = try LedgerStore(root: ledgerRoot, exclusive: true)
    }

    @Test func handlesAuthoritativeEXIFOffsetWithoutInventingOne() throws {
        let captured = try #require(CaptureDate.parseEXIF("2026:12:30 03:23:25", offset: "+08:00", fractions: "125"))
        let base = try #require(ISO8601DateFormatter().date(from: "2026-12-29T19:23:25Z"))
        #expect(captured.timeIntervalSince(base) == 0.125)
        #expect(CaptureDate.parseEXIF("2026:12:30 03:23:25", offset: "", fractions: nil) == nil)
    }

    @Test func preservesBoundariesAndDeletesOnlyTheConfirmedMediaAndProxy() async throws {
        let fixture = try Fixture()
        let photo = try fixture.write("IMG_001.jpg", "photo")
        let video = try fixture.write("VID_002.mp4", "video")
        let proxy = try fixture.write("LRV_002.lrv", "preview")
        let skipped = try fixture.write("IMG_003.jpg", "not selected")
        let orphan = try fixture.write("LRV_004.lrv", "not matched")
        let index = try fixture.write("fileinfo_list.list", "not app data")
        let engine = fixture.engine
        let scan = try await engine.scan(fixture.volume)
        #expect(scan.candidates.map(\.source.name) == ["IMG_001.jpg", "IMG_003.jpg", "VID_002.mp4"])
        let batch = try engine.start(volume: fixture.volume, selected: scan.candidates.filter { $0.source.name != "IMG_003.jpg" })
        await #expect(throws: WorkflowError.self) { try await engine.previewDeletion(batch, volume: fixture.volume) }
        try await engine.prepare(batch, volume: fixture.volume) { _, _ in }
        #expect(await fixture.photos.attempts == 0)
        #expect(try engine.store.batch(batch).items.allSatisfy { $0.phase == .prepared })
        try await engine.importPrepared(batch) { _, _ in }
        #expect(try engine.store.batch(batch).stageCleaned)
        #expect(!fixture.exists(engine.store.stagedDirectory(batch)))
        for path in [photo, video, proxy] { #expect(fixture.exists(path)) }
        let preview = try await engine.previewDeletion(batch, volume: fixture.volume)
        #expect(preview.entries.map(\.stamp.name) == ["IMG_001.jpg", "VID_002.mp4", "LRV_002.lrv"])
        #expect(fixture.exists(video))
        try await engine.delete(preview) { _, _ in }
        for path in [photo, video, proxy] { #expect(!fixture.exists(path)) }
        for path in [skipped, orphan, index] { #expect(fixture.exists(path)) }
        #expect(try !engine.store.batch(batch).hasDeletionWork)
    }

    @Test func unknownImportSurvivesRestartWithoutRetriedWriteOrDeviceDeletion() async throws {
        let fixture = try Fixture(behavior: .unknown)
        let photo = try fixture.write("IMG_001.jpg", "photo")
        let selection = try await fixture.engine.scan(fixture.volume).candidates
        let batch = try fixture.engine.start(volume: fixture.volume, selected: selection)
        try await fixture.engine.prepare(batch, volume: fixture.volume) { _, _ in }
        try await fixture.engine.importPrepared(batch) { _, _ in }
        let restarted = try fixture.restarted()
        #expect(try restarted.store.batch(batch).items.first?.phase == .pending)
        #expect(fixture.exists(restarted.store.stagedDirectory(batch)))
        await #expect(throws: WorkflowError.self) { try await restarted.importPrepared(batch) { _, _ in } }
        try await restarted.reconcile(batch)
        #expect(await fixture.photos.attempts == 1)
        #expect(try restarted.store.batch(batch).items.first?.phase == .pending)
        await #expect(throws: WorkflowError.self) { try await restarted.previewDeletion(batch, volume: fixture.volume) }
        #expect(fixture.exists(photo))
        await fixture.photos.resolve()
        try await restarted.reconcile(batch)
        #expect(try restarted.store.batch(batch).stageCleaned)
        #expect(fixture.exists(photo))
        #expect(await fixture.photos.attempts == 1)
    }

    @Test func keepsAlreadyImportedFilesOutOfLaterScansWithoutAssumingSameNameMeansSameFile() async throws {
        let fixture = try Fixture()
        let original = try fixture.write("IMG_001.jpg", "one")
        let selection = try await fixture.engine.scan(fixture.volume).candidates
        let batch = try fixture.engine.start(volume: fixture.volume, selected: selection)
        try await fixture.engine.prepare(batch, volume: fixture.volume) { _, _ in }
        try await fixture.engine.importPrepared(batch) { _, _ in }
        try fixture.engine.close(batch)
        let previous = try await fixture.engine.scan(fixture.volume)
        #expect(previous.candidates.isEmpty)
        #expect(previous.alreadyRecorded == 1)
        try Data("two".utf8).write(to: original)
        let replaced = try await fixture.engine.scan(fixture.volume)
        #expect(replaced.candidates.count == 1)
    }

    @Test func scanReportsByteProgressWhileMatchingAnAlreadyImportedVideo() async throws {
        let fixture = try Fixture()
        let engine = fixture.engine
        let video = try fixture.write("VID_001.mp4", "placeholder")
        try Data(repeating: 0x71, count: 3 * 1024 * 1024).write(to: video)
        let firstScan = try await engine.scan(fixture.volume)
        let batch = try engine.start(volume: fixture.volume, selected: firstScan.candidates)
        try await engine.prepare(batch, volume: fixture.volume) { _, _ in }
        try await engine.importPrepared(batch) { _, _ in }
        try engine.close(batch)
        _ = try fixture.write("IMG_002.jpg", "new photo")

        let events = ScanProgressEvents()
        let secondScan = try await engine.scan(fixture.volume) { name, fraction in
            events.values.withLock { $0.append((name, fraction)) }
        }
        let reported = events.values.withLock { $0 }
        #expect(reported.map(\.1) == [0, 1.0 / 3, 2.0 / 3, 1])
        #expect(reported.allSatisfy { $0.0.contains("VID_001.mp4") })
        #expect(secondScan.alreadyRecorded == 1)
        #expect(secondScan.candidates.map(\.source.name) == ["IMG_002.jpg"])

        let cancelled = Task {
            try await engine.scan(fixture.volume) { _, fraction in
                if fraction == 1 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func willNotDeleteAfterAssetDisappearsOrSourceIsReplaced() async throws {
        let fixture = try Fixture()
        let original = try fixture.write("IMG_001.jpg", "one")
        let selection = try await fixture.engine.scan(fixture.volume).candidates
        let batch = try fixture.engine.start(volume: fixture.volume, selected: selection)
        try await fixture.engine.prepare(batch, volume: fixture.volume) { _, _ in }
        try await fixture.engine.importPrepared(batch) { _, _ in }
        let preview = try await fixture.engine.previewDeletion(batch, volume: fixture.volume)
        await fixture.photos.clear()
        await #expect(throws: WorkflowError.self) { try await fixture.engine.delete(preview) { _, _ in } }
        #expect(fixture.exists(original))
        await fixture.photos.resolve()
        try Data("modified".utf8).write(to: original)
        await #expect(throws: (any Error).self) { try await fixture.engine.delete(preview) { _, _ in } }
        #expect(fixture.exists(original))
    }

    @Test func reconcilesAConfirmedInterruptionBeforeContinuingToTheMatchedProxy() async throws {
        let fixture = try Fixture()
        let original = try fixture.write("VID_001.mp4", "video")
        let proxy = try fixture.write("LRV_001.lrv", "preview")
        let selection = try await fixture.engine.scan(fixture.volume).candidates
        let batch = try fixture.engine.start(volume: fixture.volume, selected: selection)
        try await fixture.engine.prepare(batch, volume: fixture.volume) { _, _ in }
        try await fixture.engine.importPrepared(batch) { _, _ in }
        let item = try #require(fixture.engine.store.batch(batch).items.first)
        try fixture.engine.store.changeItem(batch, item.id) { $0.original = .pending }
        try FileManager.default.removeItem(at: original)
        let restarted = try fixture.restarted()
        let preview = try await restarted.previewDeletion(batch, volume: fixture.volume)
        #expect(preview.entries.map(\.stamp.name) == ["LRV_001.lrv"])
        #expect(fixture.exists(proxy))
        try await restarted.delete(preview) { _, _ in }
        #expect(!fixture.exists(proxy))
    }

    @Test func recordsActualOutputSizeAndRecoversLegacyRowsFromVerifiedStaging() async throws {
        let fixture = try Fixture()
        _ = try fixture.write("VID_001.mp4", "large video source")
        let engine = fixture.engine
        let selection = try await engine.scan(fixture.volume).candidates
        let batch = try engine.start(volume: fixture.volume, selected: selection)
        try await engine.prepare(batch, volume: fixture.volume) { _, _ in }
        let item = try #require(engine.store.batch(batch).items.first)
        #expect(item.source.size == 18)
        #expect(item.outputSize == 7)

        // An absent optional field reproduces an old journal on disk.
        try engine.store.changeItem(batch, item.id) { $0.outputSize = nil }
        let reopened = try fixture.restarted()
        #expect(try reopened.store.batch(batch).items.first?.outputSize == nil)
        let file = try reopened.store.stagingFile(batch, item)
        try Data("changed".utf8).write(to: file)
        try await reopened.recoverPreparedSizes()
        #expect(try reopened.store.batch(batch).items.first?.outputSize == nil)
        try Data("encoded".utf8).write(to: file)
        try await reopened.recoverPreparedSizes()
        #expect(try reopened.store.batch(batch).items.first?.outputSize == 7)
        try await reopened.importPrepared(batch) { _, _ in }
        #expect(!fixture.exists(reopened.store.stagedDirectory(batch)))
        let afterImport = try fixture.restarted()
        #expect(try afterImport.store.batch(batch).items.first?.outputSize == 7)
    }

    @Test func retainsStagedFilesUntilTheEntireBatchIsImported() async throws {
        let fixture = try Fixture(behavior: .rejectSecond)
        _ = try fixture.write("IMG_001.jpg", "first")
        _ = try fixture.write("IMG_002.jpg", "second")
        let selection = try await fixture.engine.scan(fixture.volume).candidates
        let batch = try fixture.engine.start(volume: fixture.volume, selected: selection)
        try await fixture.engine.prepare(batch, volume: fixture.volume) { _, _ in }
        try await fixture.engine.importPrepared(batch) { _, _ in }
        #expect(try fixture.engine.store.batch(batch).items.map(\.phase) == [.imported, .prepared])
        #expect(fixture.exists(fixture.engine.store.stagedDirectory(batch)))
        try await fixture.engine.importPrepared(batch) { _, _ in }
        #expect(try fixture.engine.store.batch(batch).stageCleaned)
        #expect(await fixture.photos.attempts == 3)
    }
}

private final class ScanProgressEvents: Sendable {
    let values = Mutex<[(String, Double)]>([])
}

private final class Fixture: Sendable {
    let root: URL
    let volume: LunaVolume
    let photos: FakePhotos
    let engine: WorkflowEngine

    init(behavior: FakePhotos.Behavior = .success) throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        root = project.appendingPathComponent(".build/integration-tests/\(UUID().uuidString)", isDirectory: true)
        let mount = root.appendingPathComponent("CameraMount", isDirectory: true)
        try FileManager.default.createDirectory(at: mount.appendingPathComponent("DCIM/Camera01", isDirectory: true),
                                                 withIntermediateDirectories: true)
        let volume = LunaVolume(id: "test-volume", root: mount, name: "Fixture Luna")
        self.volume = volume
        photos = FakePhotos(behavior: behavior)
        let store = try LedgerStore(root: root.appendingPathComponent("ImportedState", isDirectory: true))
        engine = WorkflowEngine(store: store, device: .init(volumeLookup: { [volume] }), media: FakePreparation(), photos: photos)
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    func restarted() throws -> WorkflowEngine {
        WorkflowEngine(store: try LedgerStore(root: engine.store.root), device: engine.device,
                       media: FakePreparation(), photos: photos)
    }

    func write(_ name: String, _ value: String) throws -> URL {
        let url = volume.root.appendingPathComponent("DCIM/Camera01/\(name)")
        try Data(value.utf8).write(to: url)
        return url
    }

    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}

private struct FakePreparation: PreparingMedia {
    func prepare(kind: MediaKind, source: URL, destination: URL,
                 progress: @escaping @Sendable (Double) -> Void) async throws {
        if kind == .video {
            try Data("encoded".utf8).write(to: destination)
        } else {
            try FileManager.default.copyItem(at: source, to: destination)
        }
        progress(1)
    }
}

private actor FakePhotos: ImportingPhotos {
    enum Behavior: Sendable { case success, unknown, rejectSecond }
    var attempts = 0
    private var current = Set<String>()
    let behavior: Behavior

    init(behavior: Behavior) { self.behavior = behavior }

    func authorize() async throws {}

    func importFile(_ file: URL, kind: MediaKind, recordIdentifier: @escaping @Sendable (String) throws -> Void) async throws -> String {
        attempts += 1
        if behavior == .rejectSecond, attempts == 2 {
            throw PhotosImportError.changeRejected(underlying: CocoaError(.fileWriteOutOfSpace))
        }
        let asset = String(attempts)
        try recordIdentifier(asset)
        if behavior == .unknown { throw PhotosImportError.changeOutcomeUnknown(identifier: asset, underlying: nil) }
        current.insert(asset)
        return asset
    }

    func contains(_ identifier: String) async throws -> Bool { current.contains(identifier) }
    func resolve() { current.formUnion((1...max(1, attempts)).map(String.init)) }
    func clear() { current.removeAll() }
}
