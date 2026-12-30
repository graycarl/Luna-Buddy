import CryptoKit
import Darwin
import Foundation

/// PhotoKit calls its receipt writer synchronously on a background queue. Serialize it with
/// every workflow write; never publish new in-memory state until its journal write succeeds.
final class LedgerStore: @unchecked Sendable {
    let root: URL
    private let journal: URL
    private let lock = NSLock()
    private let lease: LedgerLease?
    private var ledger: Ledger

    init(root: URL, exclusive: Bool = false) throws {
        self.root = root.standardizedFileURL
        journal = self.root.appendingPathComponent("ledger.json")
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        lease = exclusive ? try LedgerLease(self.root.appendingPathComponent("ledger.lock")) : nil
        do {
            ledger = try JSONDecoder().decode(Ledger.self, from: Data(contentsOf: journal))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            ledger = Ledger()
        }
        guard ledger.schema == 1, ledger.batches.filter({ !$0.closed }).count <= 1 else {
            throw WorkflowError.storeVersion
        }
    }

    static func openDefault() throws -> LedgerStore {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        return try LedgerStore(root: support.appendingPathComponent("Luna Buddy", isDirectory: true), exclusive: true)
    }

    func snapshot() -> Ledger { lock.withLock { ledger } }

    func update(_ change: (inout Ledger) throws -> Void) throws {
        try lock.withLock {
            var next = ledger
            try change(&next)
            let data = try JSONEncoder().encode(next)
            try data.write(to: journal, options: .atomic)
            ledger = next
        }
    }

    func batch(_ id: UUID, includingClosed: Bool = false) throws -> ImportBatch {
        guard let batch = snapshot().batches.first(where: { $0.id == id && (includingClosed || !$0.closed) }) else {
            throw WorkflowError.invalidState
        }
        return batch
    }

    func changeBatch(_ id: UUID, includingClosed: Bool = false, _ change: (inout ImportBatch) throws -> Void) throws {
        try update { value in
            guard let index = value.batches.firstIndex(where: { $0.id == id && (includingClosed || !$0.closed) }) else {
                throw WorkflowError.invalidState
            }
            try change(&value.batches[index])
        }
    }

    func changeItem(_ batch: UUID, _ id: UUID, includingClosed: Bool = false,
                    _ change: (inout BatchItem) throws -> Void) throws {
        try changeBatch(batch, includingClosed: includingClosed) { batch in
            guard let index = batch.items.firstIndex(where: { $0.id == id }) else { throw WorkflowError.invalidState }
            try change(&batch.items[index])
        }
    }

    func stagedDirectory(_ batch: UUID) -> URL {
        root.appendingPathComponent("待导入", isDirectory: true).appendingPathComponent(batch.uuidString, isDirectory: true)
    }

    func stagingFile(_ batch: UUID, _ item: BatchItem) throws -> URL {
        let name = item.source.name
        let ext = (name as NSString).pathExtension.lowercased()
        guard !name.hasPrefix("."), !name.utf8.contains(0),
              (item.kind == .photo ? ["jpg", "jpeg"].contains(ext) : ext == "mp4") else {
            throw WorkflowError.invalidState
        }
        return stagedDirectory(batch).appendingPathComponent(item.id.uuidString, isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }

    func videoSnapshot(_ batch: UUID) -> URL {
        stagedDirectory(batch).appendingPathComponent(".video-source.mp4")
    }

    /// PhotoKit opens its URL asynchronously. Submit a private copy with the original
    /// filename, not the staging path that the user can see in Finder. APFS can clone it.
    static func copyForSubmission(_ staged: URL, into directory: URL) throws -> URL {
        try removeIfPresent(directory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let copy = directory.appendingPathComponent(staged.lastPathComponent)
        guard copyfile(staged.path, copy.path, nil, UInt32(COPYFILE_CLONE)) == 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR || code == ELOOP { throw WorkflowError.stagedChanged }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return copy
    }

    func removeVideoSnapshot(_ batch: UUID) throws { try Self.removeIfPresent(videoSnapshot(batch)) }
    func removeStage(_ batch: UUID) throws { try Self.removeIfPresent(stagedDirectory(batch)) }

    private static func removeIfPresent(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }

    static func fileFingerprint(_ url: URL) throws -> (hash: String, size: Int64) {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw WorkflowError.stagedChanged }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size > 0 else {
            throw WorkflowError.stagedChanged
        }
        var digest = SHA256()
        var remaining = info.st_size
        while let data = try file.read(upToCount: 1024 * 1024), !data.isEmpty {
            try Task.checkCancellation()
            remaining -= Int64(data.count)
            guard remaining >= 0 else { throw WorkflowError.stagedChanged }
            digest.update(data: data)
        }
        var after = stat()
        guard remaining == 0, fstat(fd, &after) == 0, info.sameRevision(as: after) else {
            throw WorkflowError.stagedChanged
        }
        return (digest.finalize().map { String(format: "%02x", $0) }.joined(), info.st_size)
    }
}

/// Different copies of the app (for example, Xcode and a release build) must not
/// run independent workflows against the same journal or submit duplicate imports.
private final class LedgerLease {
    private let fd: Int32

    init(_ url: URL) throws {
        let opened = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard opened >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
            let code = errno
            close(opened)
            if code == EWOULDBLOCK { throw WorkflowError.storeInUse }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        fd = opened
    }

    deinit { close(fd) }
}
