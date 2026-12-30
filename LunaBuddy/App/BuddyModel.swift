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
            case .scan: "检查新增文件"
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
    var selection = Set<String>()
    var error: String?
    var notice: String?
    var removalPreview: RemovalPreview?
    private(set) var busy = false
    private(set) var canCancel = false
    private(set) var progress: Double?
    private(set) var activity = ""
    private(set) var reviewSelection = false
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var operation: UUID?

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
    var canReconcile: Bool { batch?.hasRecordedPending == true || batch?.fullyImported == true }
    var connectedToBatch: Bool { volume != nil && volume?.id == batch?.volumeID }
    var stagedURL: URL? { batch.flatMap { engine?.store.stagedDirectory($0.id) } }

    func refreshDevices() {
        run("正在检查 USB 设备…") { model, engine in
            let found = try await engine.discover()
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
        scan()
    }

    func disconnectSelection() {
        guard !busy, batch == nil else { return }
        volume = nil
        report = nil
        selection = []
        reviewSelection = false
        refreshDevices()
    }

    func scan() {
        guard let volume, batch == nil else { return }
        reviewSelection = false
        run("正在检查设备上的照片和视频…", cancellable: true) { model, engine in
            model.report = nil
            let scanned = try await engine.scan(volume)
            model.report = scanned
            model.selection.formIntersection(scanned.candidates.map(\.id))
        }
    }

    func review() { if !busy, !chosen.isEmpty { reviewSelection = true } }
    func backToScan() { if !busy, batch == nil { reviewSelection = false } }

    func prepare() {
        guard let volume else { return }
        let picked = chosen
        let previous = batch?.id
        run("正在准备文件…", cancellable: true) { model, engine in
            let id = try previous ?? engine.start(volume: volume, selected: picked)
            model.reload()
            try await engine.prepare(id, volume: volume, progress: model.progressReporter())
        }
    }

    func continueWithPrepared() {
        guard !busy, let id = batch?.id else { return }
        local { try $0.dropUnprepared(id) }
    }

    func importPrepared() {
        guard let id = batch?.id else { return }
        run("正在导入系统照片图库…", cancellable: true) { model, engine in
            try await engine.importPrepared(id, progress: model.progressReporter())
        }
    }

    func reconcile() {
        guard let id = batch?.id else { return }
        reconcile(id)
    }

    func reconcile(_ id: UUID) {
        let label = batch?.id == id && batch?.fullyImported == true ? "正在清理待导入目录…" : "正在核对入库记录…"
        run(label, cancellable: true) { _, engine in try await engine.reconcile(id) }
    }

    func previewRemoval() {
        guard let volume, let id = batch?.id else { return }
        removalPreview = nil
        run("正在检查设备文件…", cancellable: true) { model, engine in
            let preview = try await engine.previewDeletion(id, volume: volume)
            if preview.entries.isEmpty {
                model.notice = "这个批次没有剩余的可清理文件。"
            } else {
                model.removalPreview = preview
            }
        }
    }

    func delete(_ preview: RemovalPreview) {
        removalPreview = nil
        run("正在按确认清单删除文件…", cancellable: true) { model, engine in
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
