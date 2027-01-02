import AVFoundation
import Foundation
import Observation

@MainActor @Observable
final class BuddyModel {
    enum Step: Int, CaseIterable, Identifiable {
        case device = 1, scan, prepare, photos, delete
        var id: Int { rawValue }
        var title: String {
            switch self {
            case .device: "检查设备连接"
            case .scan: "预览并选片"
            case .prepare: "准备待导入文件"
            case .photos: "导入照片图库"
            case .delete: "清理设备"
            }
        }
    }

    private(set) var engine: WorkflowEngine?
    private(set) var batch: ImportBatch?
    private(set) var history: [ImportBatch] = []
    private(set) var volumes: [LunaVolume] = []
    private(set) var volume: LunaVolume?
    private(set) var report: ScanReport?
    private(set) var previewed: MediaPreviewSource?
    private(set) var previewVolumeUnavailable = false
    private(set) var needsRescan = false
    private var scanID = UUID()
    var selection = Set<String>()
    var error: String?
    var notice: String?
    var removalPreview: RemovalPreview?
    private(set) var busy = false
    private(set) var canCancel = false
    private(set) var progress: Double?
    private(set) var activity = ""
    private(set) var reviewSelection = false
    @ObservationIgnored private weak var previewPlayer: AVPlayer?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var operation: UUID?
    @ObservationIgnored private var unmountGeneration = 0

    init() {
        // Hosted integration tests use isolated ledgers under the project fixture root.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil || NSClassFromString("XCTestCase") != nil { return }
        do {
            engine = try WorkflowEngine(store: LedgerStore.openDefault())
            reload()
        } catch {
            self.error = "无法打开导入记录：\(error.localizedDescription)"
        }
    }

    init(engine: WorkflowEngine) {
        self.engine = engine
        reload()
    }

    var step: Step {
        if let batch {
            if batch.fullyImported && batch.stageCleaned { return .delete }
            if batch.items.contains(where: { $0.phase == .unprepared }) { return .prepare }
            return .photos
        }
        if reviewSelection, volume != nil, report != nil { return .prepare }
        return volume == nil ? .device : .scan
    }

    var chosen: [ScannedMedia] { report?.candidates.filter { selection.contains($0.id) } ?? [] }
    var selectedSize: Int64 { chosen.reduce(0) { $0 + $1.source.size } }
    var estimatedSpace: Int64 { WorkflowEngine.requiredSpace(chosen.map(\.source)) }
    var pendingCount: Int { batch?.items.filter { $0.phase == .pending }.count ?? 0 }
    var stagedCount: Int { batch?.items.filter { $0.phase == .prepared }.count ?? 0 }
    var importedCount: Int { batch?.items.filter { $0.phase == .imported }.count ?? 0 }
    var unpreparedCount: Int { batch?.items.filter { $0.phase == .unprepared }.count ?? 0 }
    var connectedToBatch: Bool { volume != nil && volume?.id == batch?.volumeID }
    var stagedURL: URL? { batch.flatMap { engine?.store.stagedDirectory($0.id) } }

    var previewLoader: MediaPreviewLoader? { engine.map { MediaPreviewLoader(device: $0.device) } }
    var canReviewSelection: Bool { !busy && !needsRescan && !chosen.isEmpty }
    var canEjectDevice: Bool { engine != nil && volume != nil && !busy && removalPreview == nil }

    func previewSource(for item: ScannedMedia) -> MediaPreviewSource? {
        guard let volume, !needsRescan, !busy, step == .scan else { return nil }
        return MediaPreviewSource(scanID: scanID, volume: volume, item: item)
    }

    func inspect(_ item: ScannedMedia) {
        guard report?.candidates.contains(item) == true else { return }
        previewed = previewSource(for: item)
    }

    func attachPreviewPlayer(_ player: AVPlayer, to source: MediaPreviewSource) -> Bool {
        guard !busy, previewed == source else { return false }
        previewPlayer?.releasePreviewItem()
        previewPlayer = player
        return true
    }

    func previewVolumeDidUnmount(at root: URL) {
        guard batch == nil, let volume, sameMount(volume.root, root) else { return }
        previewed = nil
        previewVolumeUnavailable = true
        needsRescan = true
        reviewSelection = false
        scanID = UUID()
    }

    func volumeDidUnmount(at root: URL) {
        unmountGeneration &+= 1
        volumes.removeAll { sameMount($0.root, root) }
        guard let volume, sameMount(volume.root, root) else { return }
        if batch == nil {
            previewVolumeDidUnmount(at: root)
        } else {
            self.volume = nil
            removalPreview = nil
        }
    }

    func ejectDevice() {
        guard canEjectDevice, let target = volume else { return }
        // Release playback now; macOS can decline eject if a transient preview read is still finishing.
        previewPlayer?.releasePreviewItem()
        previewed = nil
        run("正在安全弹出设备…") { model, engine in
            do {
                try await engine.device.eject(target)
                model.clearEjectTarget(target)
                model.notice = "设备已安全弹出，可以拔下 USB。"
            } catch {
                let mounted = try? await engine.device.isMounted(target)
                if mounted == false || model.volume == nil {
                    model.clearEjectTarget(target)
                    model.error = "Luna 已断开或卸载，但 macOS 未确认弹出。若设备仍连接，请在「磁盘工具」检查。"
                } else {
                    model.error = "未能弹出 Luna：\(error.localizedDescription) 请稍后重试；也可关闭占用设备的 Finder 预览或其他应用。"
                }
            }
        }
    }

    private func clearEjectTarget(_ target: LunaVolume) {
        volumes.removeAll { $0 == target }
        if volume == target { clearSelection() }
    }

    private func clearSelection() {
        volume = nil
        report = nil
        previewed = nil
        selection = []
        reviewSelection = false
        previewVolumeUnavailable = false
        needsRescan = false
        removalPreview = nil
        scanID = UUID()
    }

    private func sameMount(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.standardizedFileURL.path.utf8.elementsEqual(rhs.standardizedFileURL.path.utf8)
    }

    func refreshDevices() {
        let generation = unmountGeneration
        run("正在检查 USB 设备…") { model, engine in
            let found = try await engine.discover()
            guard model.unmountGeneration == generation else {
                model.notice = "刷新期间设备连接有变化，请再刷新一次。"
                return
            }
            model.volumes = found
            let oldID = model.batch?.volumeID ?? model.volume?.id
            model.volume = found.first { $0.id == oldID }
            if model.batch == nil, model.volume == nil {
                model.report = nil
                model.selection = []
                model.reviewSelection = false
            }
            try await engine.recoverPreparedSizes()
        }
    }

    func connect(_ volume: LunaVolume) {
        guard !busy, batch == nil else { return }
        self.volume = volume
        selection = []
        report = nil
        previewVolumeUnavailable = false
        scan()
    }

    func disconnectSelection() {
        guard !busy, batch == nil else { return }
        clearSelection()
        refreshDevices()
    }

    func scan() {
        guard let volume, batch == nil, !busy else { return }
        reviewSelection = false
        previewed = nil
        needsRescan = true
        let request = UUID()
        scanID = request
        let selectedStamps = Set(chosen.map(\.source))
        run("正在检查设备上的照片和视频…", cancellable: true) { model, engine in
            let found = try await engine.discover()
            try Task.checkCancellation()
            guard model.scanID == request else { throw CancellationError() }
            model.volumes = found
            guard let current = found.first(where: { $0.id == volume.id }) else {
                model.previewVolumeDidUnmount(at: volume.root)
                return
            }
            // Reconnection may assign the same Luna a new mount path. Keep matching checks on rescan.
            if model.volume != current { model.previewVolumeUnavailable = true }
            model.volume = current
            let scanned: ScanReport
            do {
                scanned = try await engine.scan(current)
            } catch DeviceError.volumeChanged {
                model.previewVolumeDidUnmount(at: current.root)
                return
            }
            try Task.checkCancellation()
            guard model.scanID == request else { throw CancellationError() }
            model.report = scanned
            model.selection = Set(scanned.candidates.filter { selectedStamps.contains($0.source) }.map(\.id))
            model.previewVolumeUnavailable = false
            model.needsRescan = false
        }
    }

    func review() {
        guard step == .scan, canReviewSelection else { return }
        previewed = nil
        reviewSelection = true
    }
    func backToScan() { if !busy, batch == nil { reviewSelection = false } }

    func prepare() {
        guard let volume, step == .prepare, batch != nil || !needsRescan else { return }
        let picked = chosen
        let previous = batch?.id
        let scanned = scanID
        run("正在准备文件…", cancellable: true) { model, engine in
            if previous == nil {
                try Task.checkCancellation()
                guard model.scanID == scanned, !model.needsRescan else { throw CancellationError() }
            }
            let id = try previous ?? engine.start(volume: volume, selected: picked)
            model.reload()
            try await engine.prepare(id, volume: volume, itemRecorded: { await model.reload() },
                                     progress: model.progressReporter())
        }
    }

    func continueWithPrepared() {
        guard !busy, let id = batch?.id else { return }
        local { try $0.dropUnprepared(id) }
    }

    func importPrepared() {
        guard let id = batch?.id else { return }
        run("正在导入系统照片图库…") { model, engine in
            try await engine.importPrepared(id, progress: model.progressReporter())
        }
    }

    func reconcile() {
        guard let id = batch?.id else { return }
        run("正在核对照片图库…") { _, engine in try await engine.reconcile(id) }
    }

    func previewRemoval() {
        guard let volume, let id = batch?.id else { return }
        removalPreview = nil
        run("正在核对设备和已导入的文件…") { model, engine in
            let preview = try await engine.previewDeletion(id, volume: volume)
            guard model.batch?.id == id, model.volume == volume else { return }
            if preview.entries.isEmpty {
                model.notice = "这个批次没有剩余的可清理文件。"
            } else {
                model.removalPreview = preview
            }
        }
    }

    func delete(_ preview: RemovalPreview) {
        guard !busy, removalPreview?.id == preview.id, batch?.id == preview.batchID, volume == preview.volume else { return }
        removalPreview = nil
        run("正在按确认清单删除文件…") { model, engine in
            try await engine.delete(preview, progress: model.progressReporter())
            model.notice = "已删除清单中的设备文件。"
        }
    }

    func close() {
        guard !busy, let id = batch?.id else { return }
        local {
            try $0.close(id)
            self.selection = []
            self.report = nil
            self.reviewSelection = false
        }
    }

    func cancel() { if canCancel { task?.cancel() } }

    private func reload() {
        let records = engine?.store.snapshot()
        batch = records?.active
        history = records?.batches ?? []
    }

    private func local(_ block: (WorkflowEngine) throws -> Void) {
        guard let engine else { return }
        error = nil
        do { try block(engine) } catch { self.error = error.localizedDescription }
        reload()
    }

    private func run(_ label: String, cancellable: Bool = false,
                     _ block: @escaping @MainActor (BuddyModel, WorkflowEngine) async throws -> Void) {
        guard !busy, let engine else { return }
        let id = UUID()
        operation = id
        busy = true
        canCancel = cancellable
        activity = label
        progress = nil
        error = nil
        notice = nil
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.reload()
                self.operation = nil
                self.progress = nil
                self.activity = ""
                self.busy = false
                self.canCancel = false
                self.task = nil
            }
            do { try await block(self, engine) }
            catch is CancellationError { self.notice = "已停止，已完成的记录仍然保存。" }
            catch { self.error = error.localizedDescription }
        }
    }

    private func progressReporter() -> @Sendable (String, Double) -> Void {
        let id = operation
        // Keep high-frame-rate progress callbacks from flooding the UI queue.
        let throttle = ProgressThrottle()
        return { [weak self] name, fraction in
            guard throttle.accept(name, fraction) else { return }
            Task { @MainActor [weak self] in
                guard let self, self.operation == id else { return }
                self.activity = name
                self.progress = min(1, max(0, fraction))
            }
        }
    }
}

private final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = DispatchTime(uptimeNanoseconds: 0)
    private var name = ""

    func accept(_ name: String, _ fraction: Double) -> Bool {
        lock.withLock {
            let now = DispatchTime.now()
            guard self.name != name || fraction == 1 || now.uptimeNanoseconds - last.uptimeNanoseconds >= 125_000_000 else {
                return false
            }
            self.name = name
            last = now
            return true
        }
    }
}
