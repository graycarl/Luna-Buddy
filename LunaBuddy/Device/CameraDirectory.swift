import Darwin
import Foundation

/// Descriptor-relative access ensures a symlink in the camera tree is never followed.
final class CameraDirectory {
    let root: URL
    let descriptor: Int32
    let identity: stat

    init(root: URL) throws {
        let path = root.path
        guard root.isFileURL, (root.host ?? "").isEmpty, path.hasPrefix("/"), path != "/",
              !path.utf8.contains(0) else { throw DeviceError.unsafePath(path) }
        let components = path.split(separator: "/")
        guard components.allSatisfy({ $0 != "." && $0 != ".." }) else {
            throw DeviceError.unsafePath(path)
        }

        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var current = Darwin.open("/", flags)
        guard current >= 0 else { throw DeviceError.system("open", "/", errno) }
        defer { if current >= 0 { Darwin.close(current) } }
        func descend(_ name: String) throws {
            let next = openat(current, name, flags)
            guard next >= 0 else { throw DeviceError.system("open directory", name, errno) }
            Darwin.close(current)
            current = next
        }
        for component in components { try descend(String(component)) }
        let rootDevice = try Self.status(of: current, path: path).st_dev
        for component in DeviceService.cameraComponents {
            try descend(component)
            guard try Self.status(of: current, path: component).st_dev == rootDevice else {
                throw DeviceError.unsafePath(component)
            }
        }
        identity = try Self.status(of: current, path: path)
        self.root = root
        descriptor = current
        current = -1
    }

    deinit { Darwin.close(descriptor) }

    func names() throws -> [String] {
        // Open a new directory stream; dup() would share the enumeration offset.
        let fd = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw DeviceError.system("open directory", DeviceService.cameraPath, errno) }
        guard let directory = fdopendir(fd) else {
            let code = errno
            Darwin.close(fd)
            throw DeviceError.system("read directory", DeviceService.cameraPath, code)
        }
        defer { closedir(directory) }
        var result: [String] = []
        while true {
            errno = 0
            guard let item = readdir(directory) else {
                let code = errno
                if code != 0 { throw DeviceError.system("read directory", DeviceService.cameraPath, code) }
                return result
            }
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(item.pointee.d_namlen) + 1) {
                    String(validatingCString: $0)
                }
            }
            guard let name, name != ".", name != ".." else { continue }
            result.append(name)
        }
    }

    func regularFile(named name: String) throws -> stat? {
        var info = stat()
        if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
            let code = errno
            if code == ENOENT { return nil }
            throw DeviceError.system("inspect file", name, code)
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_dev == identity.st_dev,
              info.st_nlink == 1, info.st_flags & UInt32(UF_HIDDEN) == 0 else { return nil }
        return info
    }

    func openFile(named name: String) throws -> Int32 {
        let fd = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw DeviceError.system("open file", name, errno) }
        return fd
    }

    func unlinkFile(named name: String) throws {
        // macOS has no unlink-by-file-descriptor API. Never use a recursive
        // remover; unlinkat is confined to one entry in the checked directory.
        guard unlinkat(descriptor, name, 0) == 0 else {
            throw DeviceError.system("delete file", name, errno)
        }
    }

    static func status(of fd: Int32, path: String) throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw DeviceError.system("inspect open file", path, errno) }
        return info
    }
}

extension stat {
    var modificationDate: Date {
        Date(timeIntervalSince1970: Double(st_mtimespec.tv_sec) + Double(st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    func sameObject(as other: stat) -> Bool {
        st_dev == other.st_dev && st_ino == other.st_ino && st_gen == other.st_gen &&
            st_birthtimespec.tv_sec == other.st_birthtimespec.tv_sec &&
            st_birthtimespec.tv_nsec == other.st_birthtimespec.tv_nsec
    }

    func sameRevision(as other: stat) -> Bool {
        sameObject(as: other) && st_mode == other.st_mode && st_flags == other.st_flags &&
            st_nlink == other.st_nlink && st_size == other.st_size &&
            st_mtimespec.tv_sec == other.st_mtimespec.tv_sec && st_mtimespec.tv_nsec == other.st_mtimespec.tv_nsec &&
            st_ctimespec.tv_sec == other.st_ctimespec.tv_sec && st_ctimespec.tv_nsec == other.st_ctimespec.tv_nsec
    }
}
