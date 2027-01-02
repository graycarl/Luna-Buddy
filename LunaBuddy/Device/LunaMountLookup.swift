import CoreFoundation
import DiskArbitration
import Foundation
import IOKit

/// The mount label (`Internal` on the tested camera) is for display only.
enum LunaMountLookup {
    static func mountedVolumes() throws -> [LunaVolume] {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let mounts = FileManager.default.mountedVolumeURLs(
                includingResourceValuesForKeys: [], options: []
              ) else { throw DeviceError.mountLookupFailed }

        return mounts.compactMap { root in
            guard let disk = DADiskCreateFromVolumePath(kCFAllocatorDefault, session, root as CFURL),
                  let values = DADiskCopyDescription(disk) as NSDictionary?,
                  let path = values[kDADiskDescriptionVolumePathKey] as? URL,
                  path.path == root.path,
                  (values[kDADiskDescriptionDeviceInternalKey] as? Bool) == false,
                  (values[kDADiskDescriptionDeviceProtocolKey] as? String) == "USB",
                  (values[kDADiskDescriptionVolumeKindKey] as? String) == "exfat",
                  let uuid = values[kDADiskDescriptionVolumeUUIDKey] as? NSObject,
                  CFGetTypeID(uuid) == CFUUIDGetTypeID(),
                  let serial = lunaUSBSerial(for: disk)
            else { return nil }

            // Disk Arbitration documents the UUID value as CFUUID (not NSUUID).
            let volumeUUID = unsafeDowncast(uuid, to: CFUUID.self)
            let uuidString = CFUUIDCreateString(kCFAllocatorDefault, volumeUUID) as String
            let name = values[kDADiskDescriptionVolumeNameKey] as? String ?? root.lastPathComponent
            return LunaVolume(id: "luna:\(uuidString):\(serial)", root: root, name: name)
        }
    }

    private static func lunaUSBSerial(for disk: DADisk) -> String? {
        var entry = DADiskCopyIOMedia(disk)
        guard entry != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(entry) }

        // The BSD media must descend from the tested Luna Ultra USB device, not
        // merely share a mount name or copy of the camera's directory layout.
        while IOObjectConformsTo(entry, "IOUSBHostDevice") == 0 {
            var parent: io_registry_entry_t = IO_OBJECT_NULL
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS,
                  parent != IO_OBJECT_NULL else { return nil }
            IOObjectRelease(entry)
            entry = parent
        }
        func property(_ key: String) -> Any? {
            IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        }
        guard (property("idVendor") as? NSNumber)?.intValue == 0x2e1a,
              (property("idProduct") as? NSNumber)?.intValue == 0x1009,
              let serial = property("USB Serial Number") as? String, !serial.isEmpty
        else { return nil }
        return serial
    }
}
