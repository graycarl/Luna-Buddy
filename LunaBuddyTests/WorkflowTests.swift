import Foundation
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
        #expect(await fixture.photos.lookups == 0)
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
        #expect(await fixture.photos.lookups == 2)
    }

    @Test func acceptsConfirmedImportWithoutAnIdentifierOrLibraryLookup() async throws {
        let fixture = try Fixture(behavior: .successWithoutIdentifier)
        let original = try fixture.write("IMG_001.jpg", "photo")
        let engine = fixture.engine
        let selection = try await engine.scan(fixture.volume).candidates
        let batch = try engine.start(volume: fixture.volume, selected: selection)
        try await engine.prepare(batch, volume: fixture.volume) { _, _ in }
        try await engine.importPrepared(batch) { _, _ in }
        let saved = try engine.store.batch(batch)
        #expect(saved.fullyImported)
        #expect(saved.items.first?.assetID == nil)
        #expect(saved.stageCleaned)
        #expect(!fixture.exists(engine.store.stagedDirectory(batch)))

        let restarted = try fixture.restarted()
        let preview = try await restarted.previewDeletion(batch, volume: fixture.volume)
        try await restarted.delete(preview) { _, _ in }
        #expect(!fixture.exists(original))
        #expect(await fixture.photos.lookups == 0)
    }

    @Test func submitsTheVerifiedCopyEvenIfTheStagingPathIsReplaced() async throws {
        let fixture = try Fixture()
        let original = try fixture.write("IMG_001.jpg", "photo")
        let engine = fixture.engine
        let selection = try await engine.scan(fixture.volume).candidates
        let batch = try engine.start(volume: fixture.volume, selected: selection)
        try await engine.prepare(batch, volume: fixture.volume) { _, _ in }
        let item = try #require(engine.store.batch(batch).items.first)
        await fixture.photos.replaceStagingWhenImportStarts(try engine.store.stagingFile(batch, item))
        try await engine.importPrepared(batch) { _, _ in }
        #expect(await fixture.photos.submittedContents == Data("photo".utf8))
        #expect(try engine.store.batch(batch).stageCleaned)
        #expect(fixture.exists(original))
    }

    @Test func preservesIdentifierAfterReceiptWriteFailsAndReconcilesClosedHistory() async throws {
        let fixture = try Fixture(behavior: .lostReceipt)
        let original = try fixture.write("IMG_001.jpg", "photo")
        let engine = fixture.engine
        let selection = try await engine.scan(fixture.volume).candidates
        let batch = try engine.start(volume: fixture.volume, selected: selection)
        try await engine.prepare(batch, volume: fixture.volume) { _, _ in }
        try await engine.importPrepared(batch) { _, _ in }
        let item = try #require(engine.store.batch(batch).items.first)
        #expect(item.phase == .pending)
        #expect(item.assetID == "1")

        try engine.close(batch)
        let restarted = try fixture.restarted()
        try await restarted.reconcile(batch)
        let historical = try restarted.store.batch(batch, includingClosed: true)
        #expect(historical.closed)
        #expect(historical.fullyImported)
        #expect(!historical.stageCleaned)
        #expect(fixture.exists(restarted.store.stagedDirectory(batch)))
        await #expect(throws: WorkflowError.self) { try await restarted.previewDeletion(batch, volume: fixture.volume) }
        #expect(fixture.exists(original))
        #expect(await fixture.photos.attempts == 1)
    }

    @Test func canSkipDamagedStagingAfterTheRemainingItemWasImported() async throws {
        let fixture = try Fixture()
        _ = try fixture.write("IMG_001.jpg", "first")
        _ = try fixture.write("IMG_002.jpg", "second")
        let engine = fixture.engine
        let selection = try await engine.scan(fixture.volume).candidates
        let batch = try engine.start(volume: fixture.volume, selected: selection)
        try await engine.prepare(batch, volume: fixture.volume) { _, _ in }
        let first = try #require(engine.store.batch(batch).items.first)
        try Data("wrong".utf8).write(to: engine.store.stagingFile(batch, first))
        try await engine.importPrepared(batch) { _, _ in }
        #expect(try engine.store.batch(batch).items.map(\.phase) == [.unprepared, .imported])
        #expect(try engine.store.batch(batch).canDropUnprepared)
        try engine.dropUnprepared(batch)
        try await engine.reconcile(batch)
        #expect(try engine.store.batch(batch).stageCleaned)
        #expect(await fixture.photos.attempts == 1)
    }

    @Test func videoIsPreparedFromTheSameSnapshotThatSuppliedTheSourceHash() async throws {
        let fixture = try Fixture()
        let original = try fixture.write("VID_001.mp4", "original")
        let engine = WorkflowEngine(store: fixture.engine.store, device: fixture.engine.device,
                                    media: ReplacingVideoPreparation(original: original), photos: fixture.photos)
        let selection = try await engine.scan(fixture.volume).candidates
        let batch = try engine.start(volume: fixture.volume, selected: selection)
        let snapshot = engine.store.videoSnapshot(batch)
        try FileManager.default.createDirectory(at: snapshot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("interrupted snapshot".utf8).write(to: snapshot)
        try await engine.prepare(batch, volume: fixture.volume) { _, _ in }
        let item = try #require(engine.store.batch(batch).items.first)
        #expect(item.phase == .prepared)
        let staged = try engine.store.stagingFile(batch, item)
        #expect(try Data(contentsOf: staged) == Data("original".utf8))
        #expect(!fixture.exists(snapshot))
    }

    @Test func deviceRechecksTheFileAfterRecordingDeletionIntent() throws {
        let fixture = try Fixture()
        let original = try fixture.write("IMG_001.jpg", "photo")
        let device = fixture.engine.device
        let stamp = try #require(device.scan(fixture.volume).media.first).source
        let hash = try device.fingerprint(stamp, on: fixture.volume)
        #expect(throws: DeviceError.self) {
            try device.delete(stamp, fingerprint: hash, on: fixture.volume) {
                try Data("replacement".utf8).write(to: original, options: .atomic)
            }
        }
        #expect(try Data(contentsOf: original) == Data("replacement".utf8))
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

    @Test func willNotDeleteAfterTheDeviceFileIsReplaced() async throws {
        let fixture = try Fixture()
        let original = try fixture.write("IMG_001.jpg", "one")
        let selection = try await fixture.engine.scan(fixture.volume).candidates
        let batch = try fixture.engine.start(volume: fixture.volume, selected: selection)
        try await fixture.engine.prepare(batch, volume: fixture.volume) { _, _ in }
        try await fixture.engine.importPrepared(batch) { _, _ in }
        let preview = try await fixture.engine.previewDeletion(batch, volume: fixture.volume)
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

private struct ReplacingVideoPreparation: PreparingMedia {
    let original: URL

    func prepare(kind: MediaKind, source: URL, destination: URL,
                 progress: @escaping @Sendable (Double) -> Void) async throws {
        let backup = original.appendingPathExtension("backup")
        let files = FileManager.default
        try files.moveItem(at: original, to: backup)
        defer {
            try? files.removeItem(at: original)
            try? files.moveItem(at: backup, to: original)
        }
        try Data("replaced".utf8).write(to: original)
        try files.copyItem(at: source, to: destination)
    }
}

private actor FakePhotos: ImportingPhotos {
    enum Behavior: Sendable { case success, unknown, rejectSecond, lostReceipt, successWithoutIdentifier }
    var attempts = 0
    var lookups = 0
    private(set) var submittedContents: Data?
    private var stageToReplace: URL?
    private var visible: [String: MediaKind] = [:]
    private var unresolved: [String: MediaKind] = [:]
    let behavior: Behavior

    init(behavior: Behavior) { self.behavior = behavior }

    func authorize() async throws {}

    func replaceStagingWhenImportStarts(_ file: URL) { stageToReplace = file }

    func importFile(_ file: URL, kind: MediaKind, recordIdentifier: @escaping @Sendable (String) throws -> Void) async throws -> String? {
        attempts += 1
        if let stageToReplace {
            try Data("replacement".utf8).write(to: stageToReplace, options: .atomic)
        }
        submittedContents = try Data(contentsOf: file)
        if behavior == .rejectSecond, attempts == 2 {
            throw PhotosImportError.changeRejected(underlying: CocoaError(.fileWriteOutOfSpace))
        }
        if behavior == .successWithoutIdentifier { return nil }
        let asset = String(attempts)
        if behavior == .lostReceipt {
            visible[asset] = kind
            throw PhotosImportError.identifierRecordingFailed(identifier: asset, underlying: CocoaError(.fileWriteOutOfSpace))
        }
        try recordIdentifier(asset)
        if behavior == .unknown {
            unresolved[asset] = kind
            throw PhotosImportError.changeOutcomeUnknown(identifier: asset, underlying: nil)
        }
        visible[asset] = kind
        return asset
    }

    func hasAsset(_ identifier: String, kind: MediaKind) async throws -> Bool {
        lookups += 1
        return visible[identifier] == kind
    }

    func resolve() {
        visible.merge(unresolved) { _, new in new }
        unresolved.removeAll()
    }
}
