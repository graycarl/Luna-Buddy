import Darwin
import Foundation

protocol PreparingMedia: Sendable {
    func prepare(kind: MediaKind, source: URL, destination: URL, progress: @escaping @Sendable (Double) -> Void) async throws
}
extension MediaPreparer: PreparingMedia {}

protocol ImportingPhotos: Sendable {
    func authorize() async throws
    func importFile(_ file: URL, kind: MediaKind, recordIdentifier: @escaping @Sendable (String) throws -> Void) async throws -> String
    func matches(_ identifier: String, kind: MediaKind, fingerprint: String) async throws -> Bool
}
extension PhotosService: ImportingPhotos {}

struct WorkflowEngine: Sendable {
    let store: LedgerStore
    let device: DeviceService
    let media: any PreparingMedia
    let photos: any ImportingPhotos

    init(store: LedgerStore, device: DeviceService = DeviceService(),
         media: any PreparingMedia = MediaPreparer(), photos: any ImportingPhotos = PhotosService()) {
        self.store = store
        self.device = device
        self.media = media
        self.photos = photos
    }

    @concurrent func discover() async throws -> [LunaVolume] { try device.discover() }

    /// Older journals contain the prepared hash, but not its byte count. Recover
    /// the size only from a remaining staging file that matches that hash.
    @concurrent func recoverPreparedSizes() async throws {
        guard let batch = store.snapshot().active, !batch.stageCleaned else { return }
        var recovered: [UUID: Int64] = [:]
        for item in batch.items where item.outputSize == nil && item.phase != .unprepared {
            try Task.checkCancellation()
            guard let hash = item.outputHash, let file = try? store.stagingFile(batch.id, item),
                  let output = try? LedgerStore.fileFingerprint(file), output.hash == hash else { continue }
            recovered[item.id] = output.size
        }
        guard !recovered.isEmpty else { return }
        try Task.checkCancellation()
        try store.changeBatch(batch.id) { batch in
            for index in batch.items.indices where batch.items[index].outputSize == nil {
                batch.items[index].outputSize = recovered[batch.items[index].id]
            }
        }
    }

    @concurrent func scan(_ volume: LunaVolume) async throws -> ScanReport {
        let scanned = try device.scan(volume)
        let history = store.snapshot().batches.filter { $0.volumeID == volume.id }.flatMap(\.items)
            .filter { $0.phase == .pending || $0.phase == .imported }
        let index = Dictionary(grouping: history, by: { $0.source.path })
        var new: [ScannedMedia] = []
        for item in scanned.media {
            try Task.checkCancellation()
            let possible = (index[item.source.path] ?? []).filter { $0.source.size == item.source.size }
            if !possible.isEmpty {
                let hash = try device.fingerprint(item.source, on: volume)
                if possible.contains(where: { $0.sourceHash == hash || ($0.sourceHash == nil && $0.source == item.source) }) { continue }
            }
            new.append(item)
        }
        return ScanReport(candidates: new, ignored: scanned.ignoredCount, alreadyRecorded: scanned.media.count - new.count)
    }

    func start(volume: LunaVolume, selected: [ScannedMedia]) throws -> UUID {
        guard !selected.isEmpty else { throw WorkflowError.noSelection }
        guard Set(selected.map(\.id)).count == selected.count else { throw WorkflowError.invalidState }
        let batch = ImportBatch(volumeID: volume.id, volumeName: volume.name, items: selected.map(BatchItem.init))
        try store.update { ledger in
            guard ledger.active == nil else { throw WorkflowError.anotherBatch }
            ledger.batches.append(batch)
        }
        return batch.id
    }

    @concurrent func prepare(_ id: UUID, volume: LunaVolume,
                            progress: @escaping @Sendable (String, Double) -> Void) async throws {
        let batch = try store.batch(id)
        guard batch.volumeID == volume.id else { throw WorkflowError.wrongDevice }
        let selected = batch.items.filter { $0.phase == .unprepared }
        guard !selected.isEmpty else { throw WorkflowError.invalidState }
        // Recover space from an interrupted prepare before checking free space. A snapshot
        // is never a pending import or a recoverable, verified output.
        try store.removeVideoSnapshot(id)
        let required = Self.requiredSpace(selected.map(\.source))
        try checkSpace(required)
        for item in selected {
            try Task.checkCancellation()
            let name = item.source.name
            progress(name, 0)
            do {
                // If the proxy has changed, still prepare the original but never schedule that proxy for removal.
                let proxyHash = item.proxy.flatMap { try? device.fingerprint($0, on: volume) }
                try Task.checkCancellation()
                let final = try store.stagingFile(id, item)
                let directory = final.deletingLastPathComponent()
                // The journal still says unprepared; residues after an interrupted build are not valid outputs.
                if FileManager.default.fileExists(atPath: directory.path) {
                    try FileManager.default.removeItem(at: directory)
                }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
                let working = directory.appendingPathComponent(".partial-\(UUID().uuidString)")
                    .appendingPathExtension(final.pathExtension)
                defer { try? FileManager.default.removeItem(at: working) }
                let source: URL
                let sourceHash: String
                if item.kind == .video {
                    source = store.videoSnapshot(id)
                    sourceHash = try device.snapshot(item.source, on: volume, to: source)
                } else {
                    sourceHash = try device.fingerprint(item.source, on: volume)
                    source = try device.url(for: item.source, on: volume)
                }
                defer { if item.kind == .video { try? store.removeVideoSnapshot(id) } }
                try await media.prepare(kind: item.kind, source: source, destination: working) { progress(name, $0) }
                let output = try LedgerStore.fileFingerprint(working)
                guard try device.fingerprint(item.source, on: volume) == sourceHash,
                      item.kind != .photo || sourceHash == output.hash else { throw WorkflowError.sourceChanged }
                try Task.checkCancellation()
                guard renamex_np(working.path, final.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                try store.changeItem(id, item.id) {
                    guard $0.phase == .unprepared else { throw WorkflowError.invalidState }
                    $0.sourceHash = sourceHash
                    $0.proxyHash = proxyHash
                    $0.outputHash = output.hash
                    $0.outputSize = output.size
                    $0.phase = .prepared
                    $0.problem = nil
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try store.changeItem(id, item.id) { $0.problem = error.localizedDescription }
            }
        }
    }

    /// Explicitly reduce the batch before importing. Pending or imported records are never dropped.
    func dropUnprepared(_ id: UUID) throws {
        try store.changeBatch(id) { batch in
            guard batch.canDropUnprepared else { throw WorkflowError.invalidState }
            batch.items.removeAll { $0.phase == .unprepared }
        }
    }

    @concurrent func importPrepared(_ id: UUID, progress: @escaping @Sendable (String, Double) -> Void) async throws {
        let batch = try store.batch(id)
        let ready = batch.items.filter { $0.phase == .prepared }
        guard !ready.isEmpty else { throw WorkflowError.invalidState }
        try await photos.authorize()
        for (offset, item) in ready.enumerated() {
            try Task.checkCancellation()
            progress(item.source.name, Double(offset) / Double(ready.count))
            let file = try store.stagingFile(id, item)
            let size: Int64
            do {
                let output = try LedgerStore.fileFingerprint(file)
                guard output.hash == item.outputHash, item.outputSize == nil || output.size == item.outputSize else {
                    throw WorkflowError.stagedChanged
                }
                size = output.size
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try store.changeItem(id, item.id) {
                    $0.phase = .unprepared
                    $0.outputHash = nil
                    $0.outputSize = nil
                    $0.problem = WorkflowError.stagedChanged.localizedDescription
                }
                continue
            }
            // Write-ahead: a crash after sending to Photos must not cause an automatic second import.
            try store.changeItem(id, item.id) {
                guard $0.phase == .prepared else { throw WorkflowError.invalidState }
                $0.phase = .pending
                $0.outputSize = size
                $0.assetID = nil
                $0.problem = nil
            }
            let asset: String
            do {
                let itemID = item.id
                asset = try await photos.importFile(file, kind: item.kind) { [store] identifier in
                    try store.changeItem(id, itemID) {
                        guard $0.phase == .pending, $0.assetID == nil else { throw WorkflowError.invalidState }
                        $0.assetID = identifier
                    }
                }
                do {
                    guard try await matchesLibrary(item, identifier: asset) else {
                        throw WorkflowError.assetMissing(item.source.name)
                    }
                } catch {
                    throw PhotosImportError.verificationFailed(identifier: asset, underlying: error)
                }
            } catch {
                let failure = error as? PhotosImportError
                let definitive = failure?.isDefinitive == true
                try store.changeItem(id, item.id) {
                    if definitive {
                        $0.phase = .prepared
                        $0.assetID = nil
                    } else if $0.assetID == nil, let identifier = failure?.possibleIdentifier, !identifier.isEmpty {
                        // A transient failure in the synchronous PhotoKit callback may have cleared.
                        $0.assetID = identifier
                    }
                    $0.problem = error.localizedDescription
                }
                try Task.checkCancellation()
                // Stop on ambiguity so the next user action can reconcile instead of expanding the uncertainty.
                if !definitive { break }
                continue
            }
            try store.changeItem(id, item.id) {
                guard $0.phase == .pending, $0.assetID == asset else { throw WorkflowError.invalidState }
                $0.phase = .imported
                $0.problem = nil
            }
        }
        try await cleanupIfReady(id)
    }

    @concurrent func reconcile(_ id: UUID) async throws {
        let batch = try store.batch(id, includingClosed: true)
        if batch.hasRecordedPending { try await photos.authorize() }
        for item in batch.items where item.phase == .pending {
            try Task.checkCancellation()
            guard let asset = item.assetID else { continue }
            let problem: String?
            do {
                problem = try await matchesLibrary(item, identifier: asset)
                    ? nil : WorkflowError.assetMissing(item.source.name).localizedDescription
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                problem = error.localizedDescription
            }
            try store.changeItem(id, item.id, includingClosed: true) {
                guard $0.phase == .pending, $0.assetID == asset else { throw WorkflowError.invalidState }
                if problem == nil { $0.phase = .imported }
                $0.problem = problem
            }
        }
        // A history check may update the result, but must not clear files or reopen deletion.
        if !batch.closed { try await cleanupIfReady(id) }
    }

    private func cleanupIfReady(_ id: UUID) async throws {
        let batch = try store.batch(id)
        guard batch.fullyImported, !batch.stageCleaned else { return }
        try await verifyLibrary(batch)
        try store.removeStage(id)
        try store.changeBatch(id) { $0.stageCleaned = true }
    }

    private func verifyLibrary(_ batch: ImportBatch) async throws {
        for item in batch.items {
            try Task.checkCancellation()
            guard item.phase == .imported, let asset = item.assetID,
                  try await matchesLibrary(item, identifier: asset) else { throw WorkflowError.assetMissing(item.source.name) }
        }
    }

    private func matchesLibrary(_ item: BatchItem, identifier: String) async throws -> Bool {
        guard let fingerprint = item.outputHash else { return false }
        return try await photos.matches(identifier, kind: item.kind, fingerprint: fingerprint)
    }

    @concurrent func previewDeletion(_ id: UUID, volume: LunaVolume) async throws -> RemovalPreview {
        let batch = try store.batch(id)
        guard batch.volumeID == volume.id else { throw WorkflowError.wrongDevice }
        guard batch.fullyImported, batch.stageCleaned else { throw WorkflowError.invalidState }
        try await verifyLibrary(batch)
        for item in batch.items {
            // Only an operation with a saved deletion intent can be resolved by checking absence.
            if item.original == .pending, try device.isAbsent(item.source, on: volume) {
                try store.changeItem(id, item.id) { $0.original = .deleted }
            }
            if item.companion == .pending, let proxy = item.proxy, try device.isAbsent(proxy, on: volume) {
                try store.changeItem(id, item.id) { $0.companion = .deleted }
            }
        }
        let current = try store.batch(id)
        var entries: [RemovalPreview.Entry] = []
        for item in current.items {
            try Task.checkCancellation()
            if item.original != .deleted {
                guard item.sourceHash != nil else { throw WorkflowError.invalidState }
                _ = try device.url(for: item.source, on: volume)
                entries.append(.init(itemID: item.id, stamp: item.source, isProxy: false))
            }
            if item.companion != .deleted, item.companion != .absent, let proxy = item.proxy, item.proxyHash != nil {
                if try device.isAbsent(proxy, on: volume) {
                    try store.changeItem(id, item.id) { $0.companion = .absent }
                    continue
                }
                _ = try device.url(for: proxy, on: volume)
                entries.append(.init(itemID: item.id, stamp: proxy, isProxy: true))
            }
        }
        return RemovalPreview(batchID: id, volume: volume, entries: entries)
    }

    @concurrent func delete(_ preview: RemovalPreview, progress: @escaping @Sendable (String, Double) -> Void) async throws {
        let id = preview.batchID
        let batch = try store.batch(id)
        guard batch.volumeID == preview.volume.id, batch.fullyImported, batch.stageCleaned,
              !preview.entries.isEmpty else { throw WorkflowError.invalidState }
        try await verifyLibrary(batch)
        let items = Dictionary(uniqueKeysWithValues: batch.items.map { ($0.id, $0) })
        for entry in preview.entries {
            guard let item = items[entry.itemID], entry.stamp == (entry.isProxy ? item.proxy : item.source),
                  let hash = entry.isProxy ? item.proxyHash : item.sourceHash,
                  try device.fingerprint(entry.stamp, on: preview.volume) == hash else {
                throw WorkflowError.sourceChanged
            }
        }
        for (index, entry) in preview.entries.enumerated() {
            try Task.checkCancellation()
            progress(entry.stamp.name, Double(index) / Double(preview.entries.count))
            let current = try store.batch(id)
            guard let item = current.items.first(where: { $0.id == entry.itemID }), let asset = item.assetID,
                  let hash = entry.isProxy ? item.proxyHash : item.sourceHash else { throw WorkflowError.invalidState }
            do {
                try await device.delete(entry.stamp, fingerprint: hash, on: preview.volume) {
                    guard try await matchesLibrary(item, identifier: asset) else {
                        throw WorkflowError.assetMissing(entry.stamp.name)
                    }
                    try store.changeItem(id, entry.itemID) {
                        if entry.isProxy {
                            guard $0.original == .deleted, $0.companion == .untouched || $0.companion == .pending else {
                                throw WorkflowError.invalidState
                            }
                            $0.companion = .pending
                        } else {
                            guard $0.original != .deleted else { throw WorkflowError.invalidState }
                            $0.original = .pending
                        }
                        $0.problem = nil
                    }
                }
            } catch {
                try store.changeItem(id, entry.itemID) { $0.problem = error.localizedDescription }
                throw error
            }
            try store.changeItem(id, entry.itemID) {
                if entry.isProxy { $0.companion = .deleted } else { $0.original = .deleted }
            }
        }
    }

    /// Closing a batch never touches the device. Keep any uncertain staged work for manual recovery.
    func close(_ id: UUID) throws {
        _ = try store.batch(id)
        try store.removeVideoSnapshot(id)
        try store.changeBatch(id) { $0.closed = true }
    }

    static func requiredSpace(_ files: [FileStamp]) -> Int64 {
        let limit = Int64.max / 2
        let bytes = files.reduce(Int64(0)) { min(limit, $0 + min(limit, max(0, $1.size))) }
        // Budget for the device snapshot and output without optimistic compression assumptions.
        return max(64 * 1024 * 1024, bytes * 2)
    }

    private func checkSpace(_ minimum: Int64) throws {
        let attrs = try FileManager.default.attributesOfFileSystem(forPath: store.root.path)
        if let free = (attrs[.systemFreeSize] as? NSNumber)?.int64Value, free < minimum {
            throw WorkflowError.lowSpace
        }
    }
}
