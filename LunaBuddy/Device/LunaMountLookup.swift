import CoreFoundation
import Darwin
import DiskArbitration
import Dispatch
import Foundation
import IOKit

/// The mount label (`Internal` on the tested camera) is for display only.
enum LunaMountLookup {
    private struct USBIdentity: Equatable {
        let registryID: UInt64
        let serial: String
    }

    private struct DiskHardware: Equatable {
        let mediaID: UInt64
        let usb: USBIdentity
    }

    private struct MountedDisk {
        let volume: LunaVolume
        let disk: DADisk
        let hardware: DiskHardware
    }

    private enum MountCheck {
        case beforeUnmount(URL)
        case beforeEject
        case afterEject(previousMedia: Set<String>)
    }

    private enum USBCheckError: Error { case matchingLunaPresent }

    private static let lunaVendorID = 0x2e1a
    private static let lunaProductID = 0x1009
    private static let ejectCallbacks = DispatchQueue(label: "LunaBuddy.DeviceEject")

    static func mountedVolumes() throws -> [LunaVolume] {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { throw DeviceError.mountLookupFailed }
        return try mountedDisks(session: session).map(\.volume)
    }

    @concurrent static func eject(_ volume: LunaVolume, request: DeviceEjectRequest) async throws {
        guard volume.mountIdentity != nil else { throw DeviceEjectError.targetChanged }
        guard let session = DASessionCreate(kCFAllocatorDefault) else { throw DeviceError.mountLookupFailed }
        let mounted = try mountedDisks(session: session)
        guard let index = DeviceService.exactMountIndex(for: volume, in: mounted.map(\.volume)) else {
            throw DeviceEjectError.targetChanged
        }
        let target = mounted[index]
        guard let whole = DADiskCopyWholeDisk(target.disk),
              let values = DADiskCopyDescription(whole) as NSDictionary?,
              (values[kDADiskDescriptionMediaWholeKey] as? Bool) == true,
              let wholeHardware = lunaHardware(for: whole), wholeHardware.usb == target.hardware.usb,
              let targetBSDName = DADiskGetBSDName(target.disk).map({ String(cString: $0) }),
              let wholeBSDName = DADiskGetBSDName(whole).map({ String(cString: $0) }) else {
            throw DeviceEjectError.unsafeWholeDisk
        }

        DASessionSetDispatchQueue(session, ejectCallbacks)
        defer { DASessionSetDispatchQueue(session, nil) }
        // Verify all mounts on this USB device, not just those discovery
        // recognizes as Luna volumes. Never request a whole-disk unmount.
        let initialMedia = try checkMounts(on: wholeHardware.usb, whole: (wholeBSDName, wholeHardware.mediaID),
                                           target: (targetBSDName, target.hardware.mediaID), phase: .beforeUnmount(target.volume.root))
        try Task.checkCancellation()
        if let dissent = try await diskOperation(claiming: request, { context in
            DADiskUnmount(target.disk, DADiskUnmountOptions(kDADiskUnmountOptionDefault), operationFinished, context)
        }) {
            if dissent.isBusy { throw DeviceEjectError.busy }
            throw DeviceEjectError.unmountFailed(dissent.reason)
        }

        // Unmount succeeded, but the disk may have been pulled, replaced, or
        // mounted again while waiting. Do not act on a newly looked-up disk.
        guard lunaHardware(for: target.disk) == target.hardware, lunaHardware(for: whole) == wholeHardware else {
            throw DeviceEjectError.unmountedButNotEjected("The original Luna disk is no longer available.")
        }
        let previousMedia: Set<String>
        do {
            let remainingMedia = try checkMounts(on: wholeHardware.usb, whole: (wholeBSDName, wholeHardware.mediaID),
                                                 target: (targetBSDName, target.hardware.mediaID), phase: .beforeEject)
            previousMedia = initialMedia.union(remainingMedia)
        } catch {
            throw DeviceEjectError.unmountedButNotEjected(error.localizedDescription)
        }
        if let dissent = try await diskOperation({ context in
            DADiskEject(whole, DADiskEjectOptions(kDADiskEjectOptionDefault), operationFinished, context)
        }) {
            let reason = dissent.isBusy ? "设备仍被占用" : dissent.reason
            throw DeviceEjectError.unmountedButNotEjected(reason)
        }

        // The callback confirms eject of the selected disk, not that other
        // media on the same physical USB device stayed unmounted.
        do {
            _ = try checkMounts(on: wholeHardware.usb, whole: (wholeBSDName, wholeHardware.mediaID),
                                target: (targetBSDName, target.hardware.mediaID), phase: .afterEject(previousMedia: previousMedia))
        } catch DeviceEjectError.otherMountedVolumes {
            throw DeviceEjectError.ejectedButUnplugUnverified("同一台 Luna 上仍可能有已挂载的卷")
        } catch USBCheckError.matchingLunaPresent {
            throw DeviceEjectError.ejectedButUnplugUnverified("检测到相同序列号的 Luna，设备可能已重新连接")
        } catch {
            throw DeviceEjectError.ejectedButUnplugUnverified("无法核实同一台 Luna 上的剩余卷")
        }
    }

    private static func mountedDisks(session: DASession) throws -> [MountedDisk] {
        guard let mounts = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [], options: []) else {
            throw DeviceError.mountLookupFailed
        }
        return mounts.compactMap { root in
            guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, root as CFURL),
                  let values = DADiskCopyDescription(disk) as NSDictionary?,
                  let path = values[kDADiskDescriptionVolumePathKey] as? URL,
                  path.path.utf8.elementsEqual(root.path.utf8),
                  (values[kDADiskDescriptionDeviceInternalKey] as? Bool) == false,
                  (values[kDADiskDescriptionDeviceProtocolKey] as? String) == "USB",
                  (values[kDADiskDescriptionVolumeKindKey] as? String) == "exfat",
                  let uuid = values[kDADiskDescriptionVolumeUUIDKey] as? NSObject,
                  CFGetTypeID(uuid) == CFUUIDGetTypeID(),
                  let hardware = lunaHardware(for: disk) else { return nil }

            // Disk Arbitration documents the UUID value as CFUUID (not NSUUID).
            let volumeUUID = unsafeDowncast(uuid, to: CFUUID.self)
            let uuidString = CFUUIDCreateString(kCFAllocatorDefault, volumeUUID) as String
            let name = values[kDADiskDescriptionVolumeNameKey] as? String ?? root.lastPathComponent
            let volume = LunaVolume(id: "luna:\(uuidString):\(hardware.usb.serial)", root: root, name: name,
                                    mountIdentity: hardware.mediaID)
            return MountedDisk(volume: volume, disk: disk, hardware: hardware)
        }
    }

    private static func checkMounts(
        on usb: USBIdentity, whole: (name: String, id: UInt64),
        target: (name: String, id: UInt64), phase: MountCheck
    ) throws -> Set<String> {
        let root: URL?
        let previousMedia: Set<String>?
        switch phase {
        case .beforeUnmount(let expectedRoot): (root, previousMedia) = (expectedRoot, nil)
        case .beforeEject: (root, previousMedia) = (nil, nil)
        case .afterEject(let names): (root, previousMedia) = (nil, names)
        }
        let usbDevice = try lookupUSBService(registryID: usb.registryID)
        // Disappearance is expected only after DA confirms eject. Even then,
        // the kernel mount table below must agree before we trust it.
        guard usbDevice != IO_OBJECT_NULL || previousMedia != nil else { throw DeviceEjectError.unsafeWholeDisk }
        var iterator: io_iterator_t = IO_OBJECT_NULL
        defer {
            if iterator != IO_OBJECT_NULL { IOObjectRelease(iterator) }
            if usbDevice != IO_OBJECT_NULL { IOObjectRelease(usbDevice) }
        }
        var media: [String: UInt64] = [:]
        if usbDevice != IO_OBJECT_NULL {
            // Walk the live tree to include slices, synthesized media (e.g.
            // APFS), and other LUNs of the USB device.
            guard IORegistryEntryCreateIterator(usbDevice, kIOServicePlane, IOOptionBits(kIORegistryIterateRecursively),
                                                 &iterator) == KERN_SUCCESS, iterator != IO_OBJECT_NULL else {
                throw DeviceEjectError.unsafeWholeDisk
            }
            while case let entry = IOIteratorNext(iterator), entry != IO_OBJECT_NULL {
                defer { IOObjectRelease(entry) }
                guard IOObjectConformsTo(entry, "IOMedia") != 0 else { continue }
                guard let name = property(kIOBSDNameKey, on: entry) as? String,
                      let id = registryID(of: entry), media.updateValue(id, forKey: name) == nil else {
                    throw DeviceEjectError.unsafeWholeDisk
                }
            }
            guard IOIteratorIsValid(iterator) != 0 else { throw DeviceEjectError.unsafeWholeDisk }
        }
        if previousMedia == nil {
            guard media[whole.name] == whole.id, media[target.name] == target.id else {
                throw DeviceEjectError.unsafeWholeDisk
            }
        }

        // The kernel mount table includes hidden mounts and snapshots that
        // aren't necessarily represented by ordinary Disk Arbitration volumes.
        var entries: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&entries, MNT_NOWAIT)
        guard count > 0, let entries else { throw DeviceEjectError.unsafeWholeDisk }
        defer { free(entries) }
        var sawTarget = false
        for mount in UnsafeBufferPointer(start: entries, count: Int(count)) {
            let source = withUnsafeBytes(of: mount.f_mntfromname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            // APFS snapshot sources can be written as snapshot@/dev/diskXsY.
            let sourceDevice = source.split(separator: "@").last ?? source[...]
            guard sourceDevice.hasPrefix("/dev/") else { continue }
            var name = sourceDevice.dropFirst("/dev/".count)
            if name.hasPrefix("rdisk") { name = name.dropFirst() }
            // The snapshots disagree if a known sibling has disappeared from
            // the live tree but still appears mounted. Do not claim unplug is safe.
            let bsdName = String(name)
            guard media[bsdName] != nil || previousMedia?.contains(bsdName) == true || name == whole.name ||
                    name == target.name || name.hasPrefix("\(whole.name)s") else {
                continue
            }
            guard let root, name == target.name, !sawTarget,
                  withUnsafeBytes(of: mount.f_mntonname, { $0.prefix { $0 != 0 }.elementsEqual(root.path.utf8) }) else {
                throw DeviceEjectError.otherMountedVolumes
            }
            sawTarget = true
        }
        guard iterator == IO_OBJECT_NULL || IOIteratorIsValid(iterator) != 0 else { throw DeviceEjectError.unsafeWholeDisk }
        guard root == nil || sawTarget else { throw DeviceEjectError.targetChanged }
        if usbDevice == IO_OBJECT_NULL { try verifyNoMatchingLunaUSBService(serial: usb.serial) }
        return Set(media.keys)
    }

    /// Check USB services rather than mounted exFAT volumes: a re-enumerated
    /// Luna can be registering its media or expose volumes we do not discover.
    private static func verifyNoMatchingLunaUSBService(serial: String) throws {
        guard let matching = IOServiceMatching("IOUSBHostDevice") else { throw DeviceEjectError.unsafeWholeDisk }
        var matches: io_iterator_t = IO_OBJECT_NULL
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &matches) == KERN_SUCCESS else {
            throw DeviceEjectError.unsafeWholeDisk
        }
        guard matches != IO_OBJECT_NULL else { return }
        defer { IOObjectRelease(matches) }
        while case let entry = IOIteratorNext(matches), entry != IO_OBJECT_NULL {
            defer { IOObjectRelease(entry) }
            let vendor = (property("idVendor", on: entry) as? NSNumber)?.intValue
            if let vendor, vendor != lunaVendorID { continue }
            // USB mode changes can advertise a different product ID on the same camera.
            guard let candidate = property("USB Serial Number", on: entry) as? String, !candidate.isEmpty else {
                throw DeviceEjectError.unsafeWholeDisk
            }
            if candidate.utf8.elementsEqual(serial.utf8) { throw USBCheckError.matchingLunaPresent }
        }
        guard IOIteratorIsValid(matches) != 0 else { throw DeviceEjectError.unsafeWholeDisk }
    }

    /// Unlike the single-match API, this distinguishes a failed lookup from a
    /// successful lookup with no matching (still attached) USB device.
    private static func lookupUSBService(registryID: UInt64) throws -> io_service_t {
        guard let matching = IORegistryEntryIDMatching(registryID) else { throw DeviceEjectError.unsafeWholeDisk }
        var matches: io_iterator_t = IO_OBJECT_NULL
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &matches) == KERN_SUCCESS else {
            throw DeviceEjectError.unsafeWholeDisk
        }
        guard matches != IO_OBJECT_NULL else { return IO_OBJECT_NULL }
        defer { IOObjectRelease(matches) }
        let service = IOIteratorNext(matches)
        guard service != IO_OBJECT_NULL || IOIteratorIsValid(matches) != 0 else { throw DeviceEjectError.unsafeWholeDisk }
        return service
    }

    private static func lunaHardware(for disk: DADisk) -> DiskHardware? {
        var entry = DADiskCopyIOMedia(disk)
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }
        guard let mediaID = registryID(of: entry) else { return nil }

        // The BSD media must descend from the tested Luna Ultra USB device, not
        // merely share a mount name or copy of the camera's directory layout.
        while IOObjectConformsTo(entry, "IOUSBHostDevice") == 0 {
            var parent: io_registry_entry_t = IO_OBJECT_NULL
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS,
                  parent != IO_OBJECT_NULL else { return nil }
            IOObjectRelease(entry)
            entry = parent
        }
        guard (property("idVendor", on: entry) as? NSNumber)?.intValue == lunaVendorID,
              (property("idProduct", on: entry) as? NSNumber)?.intValue == lunaProductID,
              let serial = property("USB Serial Number", on: entry) as? String, !serial.isEmpty,
              let usbID = registryID(of: entry) else { return nil }
        return DiskHardware(mediaID: mediaID, usb: USBIdentity(registryID: usbID, serial: serial))
    }

    private static func registryID(of entry: io_registry_entry_t) -> UInt64? {
        var id: UInt64 = 0
        return IORegistryEntryGetRegistryEntryID(entry, &id) == KERN_SUCCESS ? id : nil
    }

    private static func property(_ key: String, on entry: io_registry_entry_t) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    private struct Dissent: Sendable {
        let status: DAReturn
        let detail: String?

        // Darwin's unix_err(errno) encoding, as documented by DADissenter.
        private var posixCode: Int32? { (status & ~0x3fff) == (3 << 14) ? status & 0x3fff : nil }

        var isBusy: Bool {
            status == DAReturn(kDAReturnBusy) || status == DAReturn(kDAReturnExclusiveAccess) || posixCode == EBUSY
        }

        var reason: String {
            if let detail, !detail.isEmpty { return detail }
            if let posixCode, let code = POSIXErrorCode(rawValue: posixCode) { return POSIXError(code).localizedDescription }
            switch Int(status) {
            case kDAReturnNotFound: return "macOS could not find the original disk."
            case kDAReturnNotMounted: return "The volume is no longer mounted."
            case kDAReturnNotPermitted, kDAReturnNotPrivileged: return "macOS did not permit the request."
            case kDAReturnNotReady: return "The disk was not ready."
            case kDAReturnUnsupported: return "The disk does not support the requested operation."
            default: return String(format: "Disk Arbitration status 0x%08X", UInt32(bitPattern: status))
            }
        }
    }

    private final class DiskReply {
        let continuation: CheckedContinuation<Dissent?, any Error>
        init(_ continuation: CheckedContinuation<Dissent?, any Error>) { self.continuation = continuation }
    }

    private static let operationFinished: DADiskUnmountCallback = { _, dissenter, context in
        guard let context else { return }
        let reply = Unmanaged<DiskReply>.fromOpaque(context).takeRetainedValue()
        let result = dissenter.map { Dissent(status: DADissenterGetStatus($0), detail: DADissenterGetStatusString($0) as String?) }
        reply.continuation.resume(returning: result)
    }

    private nonisolated(nonsending) static func diskOperation(
        claiming request: DeviceEjectRequest? = nil, _ start: (UnsafeMutableRawPointer) -> Void
    ) async throws -> Dissent? {
        try await withCheckedThrowingContinuation { continuation in
            let reply = DiskReply(continuation)
            if let request {
                // Serialize notification invalidation with the synchronous DA submission.
                if !request.submitUnmount({ start(Unmanaged.passRetained(reply).toOpaque()) }) {
                    continuation.resume(throwing: DeviceEjectError.targetChanged)
                }
            } else {
                start(Unmanaged.passRetained(reply).toOpaque())
            }
        }
    }
}
