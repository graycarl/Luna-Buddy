import Foundation

enum MediaKind: String, Codable, Sendable { case photo, video }

struct LunaVolume: Hashable, Sendable, Identifiable {
    let id: String
    let root: URL
    let name: String
    /// Live IOMedia registry ID, scoped to this attachment; not a ledger identity.
    let mountIdentity: UInt64?

    init(id: String, root: URL, name: String, mountIdentity: UInt64? = nil) {
        self.id = id
        self.root = root
        self.name = name
        self.mountIdentity = mountIdentity
    }
}

struct FileStamp: Codable, Hashable, Sendable {
    let path: String
    let size: Int64
    let modified: Date

    var name: String { (path as NSString).lastPathComponent }
}

struct ScannedMedia: Identifiable, Hashable, Sendable {
    var id: String { source.path }
    let source: FileStamp
    let kind: MediaKind
    let proxy: FileStamp?
}

struct ScanResult: Sendable {
    let media: [ScannedMedia]
    let ignoredCount: Int
}

/// A file's Photos result and its device-cleanup result are independent facts.
struct BatchItem: Codable, Identifiable, Sendable {
    enum ImportPhase: String, Codable, Sendable { case unprepared, prepared, pending, imported }
    enum Removal: String, Codable, Sendable { case untouched, pending, deleted, absent }

    let id: UUID
    let source: FileStamp
    let kind: MediaKind
    let proxy: FileStamp?
    var sourceHash: String?
    var proxyHash: String?
    var outputHash: String?
    var outputSize: Int64?
    var phase: ImportPhase = .unprepared
    var assetID: String?
    var original: Removal = .untouched
    var companion: Removal = .untouched
    var problem: String?

    init(_ media: ScannedMedia) {
        id = UUID()
        source = media.source
        kind = media.kind
        proxy = media.proxy
    }

    var canRemoveProxy: Bool { proxy != nil && proxyHash != nil }
    var removalComplete: Bool { original == .deleted && (!canRemoveProxy || companion == .deleted || companion == .absent) }
}

struct ImportBatch: Codable, Identifiable, Sendable {
    var id = UUID()
    let volumeID: String
    let volumeName: String
    var items: [BatchItem]
    var stageCleaned = false
    var closed = false

    var fullyImported: Bool { !items.isEmpty && items.allSatisfy { $0.phase == .imported } }
    var hasDeletionWork: Bool { items.contains { !$0.removalComplete } }
}

struct Ledger: Codable, Sendable {
    var schema = 1
    var batches: [ImportBatch] = []
    var active: ImportBatch? { batches.last(where: { !$0.closed }) }
}

struct ScanReport: Sendable {
    let candidates: [ScannedMedia]
    let ignored: Int
    let alreadyRecorded: Int
}

struct RemovalPreview: Identifiable, Sendable {
    let id = UUID()
    let batchID: UUID
    let volume: LunaVolume
    let entries: [Entry]

    struct Entry: Identifiable, Sendable {
        let itemID: UUID
        let stamp: FileStamp
        let isProxy: Bool
        var id: String { stamp.path }
    }
}

enum WorkflowError: LocalizedError {
    case invalidState, anotherBatch, noSelection, storeVersion, storeInUse, stagedChanged, sourceChanged
    case wrongDevice, assetMissing(String), lowSpace

    var errorDescription: String? {
        switch self {
        case .invalidState: "这一步尚不可执行，或批次状态已变化。"
        case .anotherBatch: "请先完成或结束上一个批次。"
        case .noSelection: "请先勾选本批要处理的文件。"
        case .storeVersion: "无法打开此版本的导入记录；未重置记录或触碰设备。"
        case .storeInUse: "另一个 Luna Buddy 实例正在使用此台账。请退出该实例后再打开。"
        case .stagedChanged: "待导入文件缺失或内容已变更。请在准备步骤重新生成。"
        case .sourceChanged: "设备上的文件在处理时发生变化，未保存此结果。"
        case .wrongDevice: "请重新连接创建此批次的 Luna。"
        case .assetMissing(let name): "Photos 中无法核验“\(name)”。不会删除其设备原件。"
        case .lowSpace: "Mac 的待导入目录可用空间不足。"
        }
    }
}
