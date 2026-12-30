import CryptoKit
import Darwin
import Foundation

struct DeviceService: Sendable {
    static let cameraComponents = ["DCIM", "Camera01"]
    static let cameraPath = cameraComponents.joined(separator: "/")
    private let volumeLookup: @Sendable () throws -> [LunaVolume]

    init() {
        self.init(volumeLookup: LunaMountLookup.mountedVolumes)
    }

    /// Supply the current mounted-volume identities for filesystem-only tests.
    /// Invoked again during every operation so unplug/replacement can be simulated.
    init(volumeLookup: @escaping @Sendable () throws -> [LunaVolume]) {
        self.volumeLookup = volumeLookup
    }

    func discover() throws -> [LunaVolume] {
        let mounted = try volumeLookup()
        let counts = Dictionary(grouping: mounted, by: \.id)
        return try mounted.filter { volume in
            guard !volume.id.isEmpty, counts[volume.id]?.count == 1 else { return false }
            do {
                _ = try CameraDirectory(root: volume.root)
                return true
            } catch DeviceError.system(_, _, let code) where [ENOENT, ENOTDIR, ELOOP].contains(code) {
                return false
            } catch DeviceError.unsafePath {
                return false
            }
        }.sorted { ($0.name, $0.root.path) < ($1.name, $1.root.path) }
    }

    func scan(_ volume: LunaVolume) throws -> ScanResult {
        let camera = try checkedCamera(for: volume)
        let names = try camera.names()
        let videos = Self.groupedNames(names, prefix: "VID_", extension: ".mp4")
        let proxies = Self.groupedNames(names, prefix: "LRV_", extension: ".lrv")
        var media: [ScannedMedia] = []
        for name in names {
            try Task.checkCancellation()
            guard let kind = Self.mediaKind(of: name),
                  let info = try camera.regularFile(named: name) else { continue }
            var proxy: FileStamp?
            if kind == .video,
               let suffix = Self.suffix(of: name, prefix: "VID_", extension: ".mp4"),
               videos[suffix.lowercased()]?.count == 1,
               let matching = proxies[suffix.lowercased()], matching.count == 1,
               let proxyName = matching.first,
               proxyName.utf8.elementsEqual("LRV_\(suffix).lrv".utf8),
               let proxyInfo = try camera.regularFile(named: proxyName) {
                proxy = Self.stamp(for: proxyName, info: proxyInfo)
            }
            media.append(ScannedMedia(source: Self.stamp(for: name, info: info), kind: kind, proxy: proxy))
        }
        _ = try recheck(camera, on: volume)
        media.sort { $0.source.path.utf8.lexicographicallyPrecedes($1.source.path.utf8) }
        return ScanResult(media: media, ignoredCount: names.count - media.count)
    }

    /// Returns a validated URL for consumers requiring one. A URL cannot pin an
    /// open file; consumers should check the expected fingerprint when copying it.
    func url(for stamp: FileStamp, on volume: LunaVolume) throws -> URL {
        let name = try Self.checkedName(for: stamp)
        let camera = try checkedCamera(for: volume)
        let before = try checkedFile(stamp, name: name, in: camera)
        let current = try recheck(camera, on: volume)
        let after = try checkedFile(stamp, name: name, in: current)
        guard before.sameRevision(as: after) else { throw DeviceError.fileChanged(stamp.path) }
        return current.root.appendingPathComponent(Self.cameraComponents[0], isDirectory: true)
            .appendingPathComponent(Self.cameraComponents[1], isDirectory: true)
            .appendingPathComponent(name, isDirectory: false)
    }

    func fingerprint(_ stamp: FileStamp, on volume: LunaVolume) throws -> String {
        let file = try openCheckedFile(stamp, on: volume)
        let digest = try Self.hash(fd: file.handle.fileDescriptor, stamp: stamp)
        _ = try recheckFile(file, stamp: stamp, on: volume)
        return digest
    }

    /// Copy from the same checked descriptor that supplies the hash. URL-only readers such as
    /// AVFoundation must open this snapshot, not re-open the mutable name on the camera.
    func snapshot(_ stamp: FileStamp, on volume: LunaVolume, to destination: URL) throws -> String {
        let file = try openCheckedFile(stamp, on: volume)
        let fd = open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw DeviceError.system("create snapshot", destination.path, errno) }
        let writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            let digest = try Self.hash(fd: file.handle.fileDescriptor, stamp: stamp, copyingTo: writer)
            try writer.close()
            _ = try recheckFile(file, stamp: stamp, on: volume)
            return digest
        } catch {
            try? writer.close()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    /// Reconcile an already confirmed, interrupted deletion. A changed entry or
    /// an unmounted camera is not evidence that the old file was removed.
    func isAbsent(_ stamp: FileStamp, on volume: LunaVolume) throws -> Bool {
        let name = try Self.checkedName(for: stamp).lowercased()
        let camera = try checkedCamera(for: volume)
        let present = try camera.names().contains { $0.lowercased() == name }
        let current = try recheck(camera, on: volume)
        return try !present && !current.names().contains { $0.lowercased() == name }
    }

    /// Removes one previously approved entry. The workflow owns Photos and user
    /// confirmation, and must delete a reviewed video's original before its LRV.
    func delete(_ stamp: FileStamp, fingerprint: String, on volume: LunaVolume,
                verifyBeforeRemoval: @Sendable () async throws -> Void) async throws {
        let file = try openCheckedFile(stamp, on: volume)
        guard try Self.hash(fd: file.handle.fileDescriptor, stamp: stamp) == fingerprint else {
            throw DeviceError.fingerprintChanged(stamp.path)
        }
        // The device read can take a long time. Check Photos afterwards, then confirm the
        // checked device entry still names the same file before calling unlinkat.
        try await verifyBeforeRemoval()
        try Task.checkCancellation()
        let current = try recheckFile(file, stamp: stamp, on: volume, deleting: true)
        try current.unlinkFile(named: file.name)
    }

    private func checkedCamera(for volume: LunaVolume) throws -> CameraDirectory {
        let matches = try volumeLookup().filter { $0.id == volume.id }
        guard !volume.id.isEmpty, matches.count == 1, let match = matches.first,
              volume.root.isFileURL, (volume.root.host ?? "").isEmpty,
              match.root.path.utf8.elementsEqual(volume.root.path.utf8) else {
            throw DeviceError.volumeChanged(volume.name)
        }
        // Open the lookup's root; do not trust a caller-supplied volume URL.
        return try CameraDirectory(root: match.root)
    }

    private func recheck(_ camera: CameraDirectory, on volume: LunaVolume) throws -> CameraDirectory {
        let current = try checkedCamera(for: volume)
        guard camera.identity.sameObject(as: current.identity) else {
            throw DeviceError.volumeChanged(volume.name)
        }
        return current
    }

    private func checkedFile(
        _ stamp: FileStamp, name: String, in camera: CameraDirectory, deleting: Bool = false
    ) throws -> stat {
        // fstatat on exFAT would also accept a case alias. Require the actual
        // directory entry spelling from the scan. For proxies, reject aliases.
        let names = try camera.names()
        guard names.contains(where: { $0.utf8.elementsEqual(name.utf8) }) else {
            throw DeviceError.fileChanged(stamp.path)
        }
        if let suffix = Self.suffix(of: name, prefix: "LRV_", extension: ".lrv") {
            let foldedName = name.lowercased()
            guard names.lazy.filter({ $0.lowercased() == foldedName }).prefix(2).count == 1 else {
                throw DeviceError.fileChanged(stamp.path)
            }
            // Refuse to delete a proxy if an original with its suffix is still
            // present (including a replacement that appeared after confirmation).
            if deleting, Self.groupedNames(names, prefix: "VID_", extension: ".mp4")[suffix.lowercased()] != nil {
                throw DeviceError.originalStillPresent(stamp.path)
            }
        }
        guard let info = try camera.regularFile(named: name),
              info.st_size == stamp.size, info.modificationDate == stamp.modified else {
            throw DeviceError.fileChanged(stamp.path)
        }
        return info
    }

    private struct CheckedFile {
        let camera: CameraDirectory
        let name: String
        let before: stat
        let handle: FileHandle
    }

    private func openCheckedFile(_ stamp: FileStamp, on volume: LunaVolume) throws -> CheckedFile {
        let name = try Self.checkedName(for: stamp)
        let camera = try checkedCamera(for: volume)
        let before = try checkedFile(stamp, name: name, in: camera)
        let handle = FileHandle(fileDescriptor: try camera.openFile(named: name), closeOnDealloc: true)
        guard try before.sameRevision(as: CameraDirectory.status(of: handle.fileDescriptor, path: stamp.path)) else {
            throw DeviceError.fileChanged(stamp.path)
        }
        return CheckedFile(camera: camera, name: name, before: before, handle: handle)
    }

    private func recheckFile(_ file: CheckedFile, stamp: FileStamp, on volume: LunaVolume,
                             deleting: Bool = false) throws -> CameraDirectory {
        let current = try recheck(file.camera, on: volume)
        let opened = try CameraDirectory.status(of: file.handle.fileDescriptor, path: stamp.path)
        let named = try checkedFile(stamp, name: file.name, in: current, deleting: deleting)
        guard file.before.sameRevision(as: opened), file.before.sameRevision(as: named) else {
            throw DeviceError.fileChanged(stamp.path)
        }
        return current
    }

    private static func hash(fd: Int32, stamp: FileStamp, copyingTo writer: FileHandle? = nil) throws -> String {
        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        var remaining = stamp.size
        while true {
            try Task.checkCancellation()
            // Read a single extra byte to check EOF, but never hash past the stamp.
            let count = buffer.withUnsafeMutableBytes { bytes in
                Darwin.read(fd, bytes.baseAddress, remaining == 0 ? 1 : Int(min(remaining, Int64(bytes.count))))
            }
            if count < 0 {
                let code = errno
                if code == EINTR { continue }
                throw DeviceError.system("read file", stamp.path, code)
            }
            if count == 0, remaining == 0 { break }
            guard count > 0, count <= remaining else { throw DeviceError.fileChanged(stamp.path) }
            try buffer.withUnsafeBytes { bytes in
                let chunk = UnsafeRawBufferPointer(rebasing: bytes.prefix(count))
                hasher.update(bufferPointer: chunk)
                if let writer { try writer.write(contentsOf: Data(chunk)) }
            }
            remaining -= Int64(count)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func stamp(for name: String, info: stat) -> FileStamp {
        FileStamp(path: "\(cameraPath)/\(name)", size: info.st_size, modified: info.modificationDate)
    }

    private static func checkedName(for stamp: FileStamp) throws -> String {
        let parts = stamp.path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == cameraComponents[0], parts[1] == cameraComponents[1],
              let last = parts.last, !last.isEmpty, !last.utf8.contains(0), stamp.size >= 0 else {
            throw DeviceError.unsafePath(stamp.path)
        }
        let name = String(last)
        guard mediaKind(of: name) != nil || suffix(of: name, prefix: "LRV_", extension: ".lrv") != nil else {
            throw DeviceError.unsafePath(stamp.path)
        }
        return name
    }

    private static func mediaKind(of name: String) -> MediaKind? {
        guard !name.hasPrefix("."), let dot = name.lastIndex(of: ".") else { return nil }
        switch name[dot...].lowercased() {
        case ".jpg", ".jpeg": return .photo
        case ".mp4": return .video
        default: return nil
        }
    }

    private static func suffix(of name: String, prefix: String, extension ext: String) -> String? {
        let bytes = name.utf8
        let first = prefix.utf8.count
        let last = ext.utf8.count
        guard bytes.count > first + last, bytes.starts(with: prefix.utf8),
              bytes.suffix(last).elementsEqual(ext.utf8) else { return nil }
        return String(decoding: bytes.dropFirst(first).dropLast(last), as: UTF8.self)
    }

    private static func groupedNames(_ names: [String], prefix: String, extension ext: String) -> [String: [String]] {
        // Case variants are not exact matches, but still make the pairing ambiguous.
        var result: [String: [String]] = [:]
        for name in names {
            if let key = suffix(of: name.lowercased(), prefix: prefix.lowercased(), extension: ext) {
                result[key, default: []].append(name)
            }
        }
        return result
    }
}

enum DeviceError: LocalizedError {
    case mountLookupFailed
    case volumeChanged(String)
    case unsafePath(String)
    case fileChanged(String)
    case fingerprintChanged(String)
    case originalStillPresent(String)
    case system(String, String, Int32)

    var errorDescription: String? {
        switch self {
        case .mountLookupFailed: return "Could not inspect mounted devices."
        case .volumeChanged(let name): return "The Luna volume ‘\(name)’ was disconnected or replaced."
        case .unsafePath(let path): return "Not a supported Luna camera path: \(path)."
        case .fileChanged(let path): return "The device file is missing or changed: \(path)."
        case .fingerprintChanged(let path): return "The device file contents changed: \(path)."
        case .originalStillPresent(let path): return "The video must be deleted before its proxy: \(path)."
        case .system(let operation, let path, let code):
            let message = POSIXErrorCode(rawValue: code).map { POSIXError($0).localizedDescription } ?? "errno \(code)"
            return "Could not \(operation) ‘\(path)’: \(message)"
        }
    }
}
