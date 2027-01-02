import CryptoKit
import Darwin
import Foundation
import Synchronization

/// A single-use fence between mount notifications and the unmount submission.
final class DeviceEjectRequest: Sendable {
    private enum State { case pending, invalidated, submitted }
    private let state = Mutex<State>(.pending)

    func invalidateBeforeUnmount() {
        state.withLock {
            if case .pending = $0 { $0 = .invalidated }
        }
    }

    func submitUnmount(_ submit: () -> Void = {}) -> Bool {
        state.withLock {
            guard case .pending = $0 else { return false }
            $0 = .submitted
            submit()
            return true
        }
    }
}

struct DeviceService: Sendable {
    static let cameraComponents = ["DCIM", "Camera01"]
    static let cameraPath = cameraComponents.joined(separator: "/")
    private let volumeLookup: @Sendable () throws -> [LunaVolume]
    private let ejectVolume: @Sendable (LunaVolume, DeviceEjectRequest) async throws -> Void

    init() {
        volumeLookup = LunaMountLookup.mountedVolumes
        // The real eject operation validates its own mount snapshot and retains
        // the exact Disk Arbitration object from that validation.
        ejectVolume = LunaMountLookup.eject
    }

    /// Supply the current mounted-volume identities for filesystem-only tests.
    /// A service with injected mounts never defaults to real eject.
    init(volumeLookup: @escaping @Sendable () throws -> [LunaVolume]) {
        self.init(volumeLookup: volumeLookup, eject: { _ in throw DeviceEjectError.unavailable })
    }

    init(
        volumeLookup: @escaping @Sendable () throws -> [LunaVolume],
        eject: @escaping @Sendable (LunaVolume) async throws -> Void
    ) {
        self.volumeLookup = volumeLookup
        ejectVolume = { volume, request in
            let mounted = try volumeLookup()
            guard let index = Self.exactMountIndex(for: volume, in: mounted) else {
                throw DeviceEjectError.targetChanged
            }
            try Task.checkCancellation()
            guard request.submitUnmount() else { throw DeviceEjectError.targetChanged }
            try await eject(mounted[index])
        }
    }

    @concurrent func eject(_ volume: LunaVolume, request: DeviceEjectRequest = DeviceEjectRequest()) async throws {
        try Task.checkCancellation()
        try await ejectVolume(volume, request)
    }

    /// Unlike discovery, this deliberately does not read the camera directory.
    @concurrent func isMounted(_ volume: LunaVolume) async throws -> Bool {
        try Self.exactMountIndex(for: volume, in: volumeLookup()) != nil
    }

    static func exactMountIndex(for target: LunaVolume, in mounted: [LunaVolume]) -> Int? {
        guard !target.id.isEmpty, target.root.isFileURL, (target.root.host ?? "").isEmpty else { return nil }
        let identityMatches = mounted.indices.filter { mounted[$0].id.utf8.elementsEqual(target.id.utf8) }
        let pathMatches = mounted.indices.filter { mounted[$0].root.path.utf8.elementsEqual(target.root.path.utf8) }
        // Production volumes carry an IOMedia ID; only injected fixtures can
        // match with nil on both sides.
        guard identityMatches.count == 1, pathMatches == identityMatches, let index = identityMatches.first,
              mounted[index].mountIdentity == target.mountIdentity,
              mounted[index].root.isFileURL, (mounted[index].root.host ?? "").isEmpty else { return nil }
        return index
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
        return Self.mediaURL(name, in: current)
    }

    /// For read-only covers and repeated preview checks of an already scanned original.
    /// Use a descriptor-relative stat instead of enumerating every directory entry per row.
    func previewURL(for stamp: FileStamp, on volume: LunaVolume) throws -> URL {
        let name = try Self.checkedName(for: stamp)
        guard Self.mediaKind(of: name) != nil else { throw DeviceError.unsafePath(stamp.path) }
        let camera = try checkedCamera(for: volume)
        _ = try checkedStamp(stamp, name: name, in: camera)
        return Self.mediaURL(name, in: camera)
    }

    func checkPreviewVolume(_ volume: LunaVolume) throws {
        _ = try checkedCamera(for: volume)
    }

    private static func mediaURL(_ name: String, in camera: CameraDirectory) -> URL {
        camera.root.appendingPathComponent(cameraPath, isDirectory: true).appendingPathComponent(name, isDirectory: false)
    }

    func fingerprint(_ stamp: FileStamp, on volume: LunaVolume) throws -> String {
        try withHashedFile(stamp, on: volume) { digest, _, _ in digest }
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
    func delete(_ stamp: FileStamp, fingerprint: String, on volume: LunaVolume) throws {
        try withHashedFile(stamp, on: volume, deleting: true) { digest, camera, name in
            guard digest == fingerprint else { throw DeviceError.fingerprintChanged(stamp.path) }
            try Task.checkCancellation()
            try camera.unlinkFile(named: name)
        }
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
        return try checkedStamp(stamp, name: name, in: camera)
    }

    private func checkedStamp(_ stamp: FileStamp, name: String, in camera: CameraDirectory) throws -> stat {
        guard let info = try camera.regularFile(named: name),
              info.st_size == stamp.size, info.modificationDate == stamp.modified else {
            throw DeviceError.fileChanged(stamp.path)
        }
        return info
    }

    private func withHashedFile<Result>(
        _ stamp: FileStamp, on volume: LunaVolume, deleting: Bool = false,
        _ action: (String, CameraDirectory, String) throws -> Result
    ) throws -> Result {
        let name = try Self.checkedName(for: stamp)
        let camera = try checkedCamera(for: volume)
        let before = try checkedFile(stamp, name: name, in: camera)
        let fd = try camera.openFile(named: name)
        defer { Darwin.close(fd) }
        guard try before.sameRevision(as: CameraDirectory.status(of: fd, path: stamp.path)) else {
            throw DeviceError.fileChanged(stamp.path)
        }
        let digest = try Self.hash(fd: fd, stamp: stamp)
        let current = try recheck(camera, on: volume)
        guard try before.sameRevision(as: CameraDirectory.status(of: fd, path: stamp.path)) else {
            throw DeviceError.fileChanged(stamp.path)
        }
        let after = try checkedFile(stamp, name: name, in: current, deleting: deleting)
        guard before.sameRevision(as: after) else { throw DeviceError.fileChanged(stamp.path) }
        return try action(digest, current, name)
    }

    private static func hash(fd: Int32, stamp: FileStamp) throws -> String {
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
            buffer.withUnsafeBytes { bytes in
                hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: bytes.prefix(count)))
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

enum DeviceEjectError: LocalizedError {
    case unavailable
    case targetChanged
    case unsafeWholeDisk
    case otherMountedVolumes
    case busy
    case unmountFailed(String)
    case unmountedButNotEjected(String)
    case ejectedButUnplugUnverified(String)

    var errorDescription: String? {
        switch self {
        case .unavailable: return "此设备不支持弹出。"
        case .targetChanged: return "所选 Luna 已断开或挂载位置已变化，请刷新设备。"
        case .unsafeWholeDisk: return "无法确认只会影响所选 Luna，未弹出设备。"
        case .otherMountedVolumes: return "Luna 上还有其他已挂载的卷，请先卸载它们再重试。"
        case .busy: return "Luna 正被占用。请关闭 Finder 预览或正在使用它的其他应用，再重试。"
        case .unmountFailed(let reason): return "未能卸载 Luna：\(reason)"
        case .unmountedButNotEjected(let reason):
            return "Luna 已卸载，但 macOS 未确认安全弹出（\(reason)）。若仍连接，请在「磁盘工具」弹出，或重新装载后回到 App 刷新设备。"
        case .ejectedButUnplugUnverified(let reason):
            return "macOS 已弹出所选磁盘，但无法确认可以安全拔下 USB（\(reason)）。请在「磁盘工具」检查 Luna 上是否还有已挂载的卷。"
        }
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
