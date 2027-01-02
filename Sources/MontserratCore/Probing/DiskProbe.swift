import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(IOKit)
import IOKit
import IOKit.storage
#endif
#if canImport(DiskArbitration)
import DiskArbitration
#endif

public enum DiskProbe {
    /// Normalizes a device string (e.g. "/dev/rdisk4s1" or "/dev/disk4s1") into a bare BSD name ("disk4s1")
    public static func cleanBSDName(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("/dev/r") {
            s = String(s.dropFirst("/dev/r".count))
        } else if s.hasPrefix("/dev/") {
            s = String(s.dropFirst("/dev/".count))
        } else if s.hasPrefix("rdisk"), isBareBSDDeviceName(s) {
            s = String(s.dropFirst("r".count))
        }
        return s
    }

    /// Returns true when `raw` is a bare BSD disk identifier such as `disk4`, `disk4s1`, or `rdisk4s1`.
    public static func isBareBSDDeviceName(_ raw: String) -> Bool {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let body: Substring
        if s.hasPrefix("rdisk") {
            body = s.dropFirst("rdisk".count)
        } else if s.hasPrefix("disk") {
            body = s.dropFirst("disk".count)
        } else {
            return false
        }
        guard let first = body.first, first.isNumber else { return false }
        var idx = body.startIndex
        while idx < body.endIndex && body[idx].isNumber {
            idx = body.index(after: idx)
        }
        while idx < body.endIndex {
            guard body[idx] == "s" else { return false }
            idx = body.index(after: idx)
            let sliceStart = idx
            while idx < body.endIndex && body[idx].isNumber {
                idx = body.index(after: idx)
            }
            if idx == sliceStart { return false }
        }
        return true
    }

    /// Canonicalizes a target path by normalizing bare BSD device names (`disk4s1` -> `/dev/disk4s1`),
    /// resolving symlinks and `//`/`..` via `realpath()`, and standardizing non-existent paths.
    public static func normalizeTargetPath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        if isBareBSDDeviceName(trimmed) {
            return "/dev/\(trimmed)"
        }
        #if canImport(Darwin)
        if let resolved = Darwin.realpath(trimmed, nil) {
            defer { free(resolved) }
            return String(cString: resolved)
        }
        #endif
        if trimmed.hasPrefix("/") {
            return URL(fileURLWithPath: trimmed).resolvingSymlinksInPath().standardized.path
        }
        return (trimmed as NSString).standardizingPath
    }

    /// Returns true if `raw` resolves to a `/dev/*` path or to a block/character device node (`S_ISBLK`/`S_ISCHR`).
    /// Used to prevent symlink, non-canonical path (`//dev/disk0`, `/dev/../dev/disk0`), or `mknod` bypasses
    /// of `SafetyPolicy.validateBlockDevice`.
    public static func isDevicePath(_ raw: String) -> Bool {
        let canonical = normalizeTargetPath(raw)
        if canonical.hasPrefix("/dev/") {
            return true
        }
        #if canImport(Darwin)
        var st = stat()
        if stat(canonical, &st) == 0 {
            let modeType = st.st_mode & S_IFMT
            if modeType == S_IFBLK || modeType == S_IFCHR {
                return true
            }
        }
        #endif
        return false
    }

    /// Extracts the parent whole-disk BSD name from a slice BSD name (e.g. "disk4s1" -> "disk4")
    public static func extractWholeDiskBSDName(_ raw: String) -> String {
        let clean = cleanBSDName(raw)
        guard clean.hasPrefix("disk") else { return clean }
        let afterDisk = clean.dropFirst("disk".count)
        let digits = afterDisk.prefix(while: { $0.isNumber })
        guard !digits.isEmpty else { return clean }
        return "disk\(digits)"
    }

    /// Returns true if a mount path belongs to macOS system Cryptex, Xcode Simulator runtime, or DDI mounts.
    public static func isSystemRuntimeMountPath(_ path: String?) -> Bool {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return false
        }
        let prefixes = [
            "/private/var/run/com.apple.security.cryptexd",
            "/var/run/com.apple.security.cryptexd",
            "/System/Developer",
            "/System/Volumes/",
            "/Library/Developer/CoreSimulator",
            "/Library/Developer/Cryptexes",
            "/private/var/db/cryptex"
        ]
        return prefixes.contains { raw == $0 || raw.hasPrefix($0 + "/") || ($0.hasSuffix("/") && raw.hasPrefix($0)) }
    }

    /// Lists all disks currently connected to the system using native IOKit + DiskArbitration
    /// (zero subprocess spawns; falls back to diskutil only if native APIs are unavailable).
    public static func listDisks(includeInternal: Bool = false) -> [DiskInfo] {
        let activeRecords = MountManager.shared.allRecordedMounts()
        let activeSysMounts = Set(MountTable.entries().map { MountTable.canonicalPath($0.on) })

        #if canImport(IOKit) && canImport(DiskArbitration)
        if let snapshot = nativeMediaSnapshot() {
            let mediaMap = snapshot.descriptions
            let systemRuntimeWholeDisks = snapshot.systemRuntimeWholeDisks
            var wholeDisks: [(bsdName: String, desc: [String: Any])] = []
            var partitionsByWhole: [String: [String]] = [:]

            for (bsdName, desc) in mediaMap {
                let isWhole = (desc[kDADiskDescriptionMediaWholeKey as String] as? Bool) ?? false
                if isWhole {
                    wholeDisks.append((bsdName, desc))
                } else {
                    let parentWhole = nativeParentWholeBSDName(bsdName: bsdName, desc: desc)
                    partitionsByWhole[parentWhole, default: []].append(bsdName)
                }
            }

            wholeDisks.sort {
                $0.bsdName.localizedStandardCompare($1.bsdName) == .orderedAscending
            }

            var results: [DiskInfo] = []
            for entry in wholeDisks {
                let isSystemRuntime = systemRuntimeWholeDisks.contains(entry.bsdName)
                if !includeInternal {
                    let isInternal = (entry.desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool) ?? false
                    if isInternal || isSystemRuntime {
                        continue
                    }
                }
                let childParts = (partitionsByWhole[entry.bsdName] ?? []).sorted {
                    $0.localizedStandardCompare($1) == .orderedAscending
                }
                guard let diskInfo = buildDiskInfoFromDA(
                    bsdName: entry.bsdName,
                    desc: entry.desc,
                    includeVolumes: true,
                    childPartitionIDs: childParts,
                    mediaMap: mediaMap,
                    activeRecords: activeRecords,
                    activeSysMounts: activeSysMounts,
                    isSystemRuntimeDisk: isSystemRuntime
                ) else { continue }

                if !includeInternal && diskInfo.isInternal {
                    continue
                }
                results.append(diskInfo)
            }
            return results
        }
        #endif

        return listDisksViaDiskutil(
            includeInternal: includeInternal,
            activeRecords: activeRecords,
            activeSysMounts: activeSysMounts
        )
    }

    private static func listDisksViaDiskutil(
        includeInternal: Bool,
        activeRecords: [MountRecord],
        activeSysMounts: Set<String>
    ) -> [DiskInfo] {
        let listArgs = includeInternal ? ["list", "-plist"] : ["list", "-plist", "external"]
        guard let listOutput = try? CommandRunner.run("/usr/sbin/diskutil", arguments: listArgs),
              listOutput.isSuccess,
              let listData = listOutput.stdout.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: listData, format: nil) as? [String: Any],
              let allDisks = plist["AllDisksAndPartitions"] as? [[String: Any]] else {
            return []
        }

        var results: [DiskInfo] = []

        for diskDict in allDisks {
            guard let bsdName = diskDict["DeviceIdentifier"] as? String else { continue }
            var prefetchedPartitions: [String] = []
            if let parts = diskDict["Partitions"] as? [[String: Any]] {
                for p in parts {
                    if let pId = p["DeviceIdentifier"] as? String {
                        prefetchedPartitions.append(pId)
                    }
                }
            }
            guard let diskInfo = inspectDiskViaDiskutil(
                bsdName: bsdName,
                includeVolumes: true,
                prefetchedPartitionIDs: prefetchedPartitions,
                activeRecords: activeRecords,
                activeSysMounts: activeSysMounts
            ) else { continue }

            if !includeInternal && diskInfo.isInternal {
                continue
            }
            results.append(diskInfo)
        }

        return results
    }

    /// Inspects a specific disk or partition BSD name (e.g. "disk4" or "disk4s2")
    public static func inspectDisk(bsdName: String, includeVolumes: Bool = true) -> DiskInfo? {
        let cleanBsd = cleanBSDName(bsdName)
        guard !cleanBsd.isEmpty else { return nil }

        #if canImport(IOKit) && canImport(DiskArbitration)
        if let desc = nativeDescription(for: cleanBsd) {
            let snapshot = nativeMediaSnapshot()
            let mediaMap = includeVolumes ? snapshot?.descriptions : nil
            let wholeDiskBsd = nativeParentWholeBSDName(bsdName: cleanBsd, desc: desc)
            let isSystemRuntime = snapshot?.systemRuntimeWholeDisks.contains(wholeDiskBsd) ?? false
            let childParts: [String]
            if includeVolumes, let mediaMap {
                let isWhole = (desc[kDADiskDescriptionMediaWholeKey as String] as? Bool) ?? true
                if isWhole {
                    childParts = mediaMap.compactMap { (name, d) -> String? in
                        let whole = (d[kDADiskDescriptionMediaWholeKey as String] as? Bool) ?? false
                        guard !whole else { return nil }
                        return nativeParentWholeBSDName(bsdName: name, desc: d) == cleanBsd ? name : nil
                    }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                } else {
                    childParts = []
                }
            } else {
                childParts = []
            }
            if let diskInfo = buildDiskInfoFromDA(
                bsdName: cleanBsd,
                desc: desc,
                includeVolumes: includeVolumes,
                childPartitionIDs: childParts,
                mediaMap: mediaMap,
                activeRecords: nil,
                activeSysMounts: nil,
                isSystemRuntimeDisk: isSystemRuntime
            ) {
                return diskInfo
            }
        }
        #endif

        return inspectDiskViaDiskutil(
            bsdName: cleanBsd,
            includeVolumes: includeVolumes,
            prefetchedPartitionIDs: nil,
            activeRecords: nil,
            activeSysMounts: nil
        )
    }

    #if canImport(IOKit) && canImport(DiskArbitration)
    private static func nativeParentWholeBSDName(bsdName: String, desc: [String: Any]) -> String {
        if let unit = (desc[kDADiskDescriptionMediaBSDUnitKey as String] as? NSNumber)?.intValue, unit >= 0 {
            return "disk\(unit)"
        }
        return extractWholeDiskBSDName(bsdName)
    }

    private static func extractCFUUIDString(_ value: Any?) -> String? {
        guard let value else { return nil }
        if let s = value as? String {
            return s.isEmpty ? nil : s
        }
        let cf = value as CFTypeRef
        if CFGetTypeID(cf) == CFUUIDGetTypeID() {
            let uuid = unsafeBitCast(cf, to: CFUUID.self)
            return CFUUIDCreateString(kCFAllocatorDefault, uuid) as String?
        }
        return nil
    }

    private static func nativeDescription(for bsdName: String) -> [String: Any]? {
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, bsdName),
              let desc = DADiskCopyDescription(disk) as? [String: Any] else {
            return nil
        }
        return desc
    }

    private struct NativeMediaSnapshot {
        let descriptions: [String: [String: Any]]
        let systemRuntimeWholeDisks: Set<String>
    }

    private static func ancestorWholeDisks(for service: io_object_t) -> Set<String> {
        var wholeDisks = Set<String>()
        var current: io_object_t = service
        IOObjectRetain(current)
        for _ in 0..<12 {
            var parent: io_object_t = 0
            let kr = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            IOObjectRelease(current)
            guard kr == KERN_SUCCESS, parent != 0 else { break }
            current = parent
            if let parentBSD = IORegistryEntryCreateCFProperty(
                current,
                kIOBSDNameKey as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? String {
                wholeDisks.insert(extractWholeDiskBSDName(parentBSD))
            }
        }
        IOObjectRelease(current)
        return wholeDisks
    }

    private static func nativeMediaSnapshot() -> NativeMediaSnapshot? {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return nil }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOMediaClass), &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }

        var map: [String: [String: Any]] = [:]
        var ancestorsByBSD: [String: Set<String>] = [:]
        var service = IOIteratorNext(iter)
        while service != 0 {
            defer {
                IOObjectRelease(service)
                service = IOIteratorNext(iter)
            }
            guard let cfName = IORegistryEntryCreateCFProperty(
                service,
                kIOBSDNameKey as CFString,
                kCFAllocatorDefault,
                0
            )?.takeRetainedValue() as? String else {
                continue
            }
            if let disk = DADiskCreateFromBSDName(kCFAllocatorDefault, session, cfName),
               let desc = DADiskCopyDescription(disk) as? [String: Any] {
                map[cfName] = desc
                ancestorsByBSD[cfName] = ancestorWholeDisks(for: service)
            }
        }

        // Identify macOS Cryptex, Xcode Simulator runtime, and Developer DDI disk images
        // (both the synthesized APFS container and its backing physical store disk image).
        var systemRuntimeWholeDisks = Set<String>()
        for (bsdName, desc) in map {
            let volPath = (desc[kDADiskDescriptionVolumePathKey as String] as? URL)?.path
            if isSystemRuntimeMountPath(volPath) {
                let ownWhole = nativeParentWholeBSDName(bsdName: bsdName, desc: desc)
                systemRuntimeWholeDisks.insert(ownWhole)
                if let ancestors = ancestorsByBSD[bsdName] {
                    systemRuntimeWholeDisks.formUnion(ancestors)
                }
                if let wholeAncestors = ancestorsByBSD[ownWhole] {
                    systemRuntimeWholeDisks.formUnion(wholeAncestors)
                }
            }
        }

        return NativeMediaSnapshot(descriptions: map, systemRuntimeWholeDisks: systemRuntimeWholeDisks)
    }

    private static func buildDiskInfoFromDA(
        bsdName: String,
        desc: [String: Any],
        includeVolumes: Bool,
        childPartitionIDs: [String],
        mediaMap: [String: [String: Any]]?,
        activeRecords: [MountRecord]?,
        activeSysMounts: Set<String>?,
        isSystemRuntimeDisk: Bool = false
    ) -> DiskInfo? {
        let isWholeDisk = (desc[kDADiskDescriptionMediaWholeKey as String] as? Bool) ?? true
        let wholeDiskBsd = nativeParentWholeBSDName(bsdName: bsdName, desc: desc)
        let rawMediaName = (desc[kDADiskDescriptionMediaNameKey as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceModel = (desc[kDADiskDescriptionDeviceModelKey as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let mediaName = (rawMediaName?.isEmpty == false ? rawMediaName! : (!deviceModel.isEmpty ? deviceModel : bsdName))
        let size = (desc[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.uint64Value ?? 0
        let isInternal = (desc[kDADiskDescriptionDeviceInternalKey as String] as? Bool) ?? false
        let isRemovable = (desc[kDADiskDescriptionMediaRemovableKey as String] as? Bool) ?? false
        let isEjectable = (desc[kDADiskDescriptionMediaEjectableKey as String] as? Bool) ?? false
        let rawProto = desc[kDADiskDescriptionDeviceProtocolKey as String] as? String
        let devicePath = (desc[kDADiskDescriptionDevicePathKey as String] as? String) ?? ""
        let isDiskImage = !isInternal && (
            deviceModel == "Disk Image" ||
            rawProto == "Disk Image" ||
            devicePath.contains("IODiskImageBlockStorageDevice") ||
            devicePath.contains("IOHDIX")
        )
        let bus = isDiskImage ? "Disk Image" : rawProto
        let content = (desc[kDADiskDescriptionMediaContentKey as String] as? String) ?? ""
        let lowerContent = content.lowercased()
        let upperContent = content.uppercased()
        let isApfsContainer = lowerContent.contains("apple_apfs")
            || upperContent == "EF57347C-0000-11AA-AA11-00306543ECAC"
            || upperContent == "7C3457EF-0000-11AA-AA11-00306543ECAC"
            || upperContent == "41504653-0000-11AA-AA11-00306543ECAC"
            || mediaName == "AppleAPFSMedia"
        let isProtected = isInternal || isApfsContainer || isSystemRuntimeDisk

        var volumes: [VolumeInfo] = []
        if includeVolumes {
            let recordsSnapshot = activeRecords ?? MountManager.shared.allRecordedMounts()
            let sysMountsSnapshot = activeSysMounts ?? Set(MountTable.entries().map { MountTable.canonicalPath($0.on) })

            if isWholeDisk {
                if !childPartitionIDs.isEmpty {
                    for pBsd in childPartitionIDs {
                        let pDesc = mediaMap?[pBsd] ?? nativeDescription(for: pBsd)
                        if let pDesc,
                           let vol = buildVolumeInfoFromDA(
                            bsdName: pBsd,
                            desc: pDesc,
                            parentDisk: wholeDiskBsd,
                            activeRecords: recordsSnapshot,
                            activeSysMounts: sysMountsSnapshot
                           ) {
                            volumes.append(vol)
                        }
                    }
                } else {
                    let isPartitionScheme = lowerContent.contains("partition_scheme")
                    if !isPartitionScheme {
                        if let vol = buildVolumeInfoFromDA(
                            bsdName: bsdName,
                            desc: desc,
                            parentDisk: wholeDiskBsd,
                            activeRecords: recordsSnapshot,
                            activeSysMounts: sysMountsSnapshot
                        ) {
                            volumes.append(vol)
                        }
                    }
                }
            } else {
                if let vol = buildVolumeInfoFromDA(
                    bsdName: bsdName,
                    desc: desc,
                    parentDisk: wholeDiskBsd,
                    activeRecords: recordsSnapshot,
                    activeSysMounts: sysMountsSnapshot
                ) {
                    volumes.append(vol)
                }
            }
        }

        return DiskInfo(
            bsdName: bsdName,
            size: size,
            name: mediaName,
            connection: bus,
            isInternal: isInternal,
            isRemovable: isRemovable,
            isEjectable: isEjectable,
            isDiskImage: isDiskImage,
            isProtected: isProtected,
            volumes: volumes
        )
    }

    private static func buildVolumeInfoFromDA(
        bsdName: String,
        desc: [String: Any],
        parentDisk: String?,
        activeRecords: [MountRecord]?,
        activeSysMounts: Set<String>?
    ) -> VolumeInfo? {
        let wholeDiskBsd = parentDisk ?? nativeParentWholeBSDName(bsdName: bsdName, desc: desc)
        let size = (desc[kDADiskDescriptionMediaSizeKey as String] as? NSNumber)?.uint64Value ?? 0
        let rawContent = (desc[kDADiskDescriptionMediaContentKey as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let partType = (rawContent?.isEmpty == false) ? rawContent : nil
        let partUUID = extractCFUUIDString(desc[kDADiskDescriptionMediaUUIDKey as String])
        let rawMountPath = (desc[kDADiskDescriptionVolumePathKey as String] as? URL)?.path
        let sysMount: String?
        if let rawMountPath, !rawMountPath.isEmpty {
            sysMount = (rawMountPath.count > 1 && rawMountPath.hasSuffix("/"))
                ? String(rawMountPath.dropLast())
                : rawMountPath
        } else {
            sysMount = nil
        }

        let daVolName = desc[kDADiskDescriptionVolumeNameKey as String] as? String
        let daVolUUID = extractCFUUIDString(desc[kDADiskDescriptionVolumeUUIDKey as String])
        let rawFs = ((desc[kDADiskDescriptionVolumeKindKey as String] as? String)
            ?? (desc[kDADiskDescriptionVolumeTypeKey as String] as? String)
            ?? "").lowercased()

        let devPath = "/dev/\(bsdName)"
        let probeResult = SuperblockProbe.probe(path: devPath)

        let fsKind: FileSystemKind
        let fsState: FileSystemState
        let label: String?
        let uuid: String?
        let isVerified: Bool

        if let probe = probeResult {
            fsKind = probe.fileSystem
            fsState = probe.state
            label = probe.label ?? daVolName
            uuid = probe.uuid ?? daVolUUID
            isVerified = true
        } else {
            fsKind = classifyFallbackFileSystem(rawFs: rawFs, content: partType ?? "")
            fsState = .unknown
            label = daVolName
            uuid = daVolUUID
            isVerified = false
        }

        let fsInfo = FileSystemInfo(
            kind: fsKind,
            label: label,
            uuid: uuid,
            state: fsState,
            isVerified: isVerified
        )

        let recordsSnapshot = activeRecords ?? MountManager.shared.allRecordedMounts()
        let sysMountsSnapshot = activeSysMounts ?? Set(MountTable.entries().map { MountTable.canonicalPath($0.on) })
        let montMount = recordsSnapshot.first(where: { rec in
            let matchesBsd = rec.matchesDevice(bsdName)
            let stdMount = MountTable.canonicalPath(rec.mountPoint)
            return matchesBsd && sysMountsSnapshot.contains(stdMount)
        })?.mountPoint

        return VolumeInfo(
            bsdName: bsdName,
            wholeDiskBSDName: wholeDiskBsd,
            size: size,
            partitionType: partType,
            partitionUUID: partUUID,
            fileSystem: fsInfo,
            systemMountPoint: sysMount,
            montserratMountPoint: montMount
        )
    }
    #endif

    private static func classifyFallbackFileSystem(rawFs: String, content: String) -> FileSystemKind {
        let lowerFs = rawFs.lowercased()
        let lowerContent = content.lowercased()
        let upperContent = content.uppercased()
        if lowerFs.contains("ext4") || lowerContent.contains("ext4") { return .ext4 }
        if lowerFs.contains("ext3") || lowerContent.contains("ext3") { return .ext3 }
        if lowerFs.contains("ext2") || lowerContent.contains("ext2") { return .ext2 }
        if lowerFs.contains("btrfs") || lowerContent.contains("btrfs") { return .btrfs }
        if lowerFs.contains("xfs") || lowerContent.contains("xfs") { return .xfs }
        if lowerFs.contains("f2fs") || lowerContent.contains("f2fs") { return .f2fs }
        if lowerFs.contains("reiser") || lowerContent.contains("reiser") { return .reiserfs }
        if lowerFs.contains("squash") || lowerContent.contains("squash") { return .squashfs }
        if lowerFs.contains("cd9660") || lowerFs.contains("iso9660") || lowerContent.contains("cd_rom") { return .iso9660 }
        if lowerFs.contains("ufs") || lowerContent.contains("freebsd-ufs") || lowerContent.contains("openbsd") { return .ufs }
        if lowerFs.contains("jfs") { return .jfs }
        if lowerFs.contains("zfs") || lowerContent.contains("zfs") { return .zfs }
        if lowerContent.contains("linux_lvm") || upperContent == "E6D6D379-F507-44C2-A23C-238F2A3DF928" { return .lvm2 }
        if lowerContent.contains("linux_raid") || upperContent == "A19D880F-05FC-4D3B-A006-743F0F84911E" { return .linuxRaid }
        if lowerContent.contains("linux_swap") || upperContent == "0657FD6D-A4AB-43C4-84E5-0933C84B4F4F" { return .linuxSwap }
        if lowerFs.contains("linux") || lowerContent.contains("linux") || upperContent == "0FC63DAF-8483-4772-8E79-3D69D8477DE4" { return .ext4 }
        if lowerFs.contains("ntfs") || lowerContent.contains("ntfs") || lowerContent.contains("windows_ntfs") { return .ntfs }
        if lowerFs.contains("exfat") || lowerContent.contains("exfat") { return .exfat }
        if lowerFs.contains("ms-dos") || lowerFs.contains("msdos") || lowerFs.contains("fat32") || lowerContent.contains("dos") { return .fat32 }
        if lowerFs.contains("apfs") || lowerContent.contains("apfs")
            || upperContent == "7C3457EF-0000-11AA-AA11-00306543ECAC"
            || upperContent == "EF57347C-0000-11AA-AA11-00306543ECAC"
            || upperContent == "41504653-0000-11AA-AA11-00306543ECAC" { return .apfs }
        if lowerFs.contains("hfs") || lowerContent.contains("hfs") || upperContent == "48465300-0000-11AA-AA11-00306543ECAC" { return .hfsplus }
        return .unknown
    }

    private static func inspectDiskViaDiskutil(
        bsdName: String,
        includeVolumes: Bool,
        prefetchedPartitionIDs: [String]?,
        activeRecords: [MountRecord]?,
        activeSysMounts: Set<String>?
    ) -> DiskInfo? {
        let cleanBsd = cleanBSDName(bsdName)
        guard !cleanBsd.isEmpty,
              let infoResult = try? CommandRunner.run("/usr/sbin/diskutil", arguments: ["info", "-plist", cleanBsd]),
              infoResult.isSuccess,
              let data = infoResult.stdout.data(using: .utf8),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }

        let isWholeDisk = (dict["WholeDisk"] as? Bool) ?? true
        let wholeDiskBsd = (dict["ParentWholeDisk"] as? String) ?? extractWholeDiskBSDName(cleanBsd)
        let mediaName = (dict["MediaName"] as? String) ?? (dict["IORegistryEntryName"] as? String) ?? cleanBsd
        let size = (dict["TotalSize"] as? UInt64) ?? UInt64((dict["Size"] as? Int64) ?? 0)
        let bus = dict["BusProtocol"] as? String
        let isInternal = (dict["Internal"] as? Bool) ?? false
        let isRemovable = (dict["RemovableMedia"] as? Bool) ?? false
        let isEjectable = (dict["Ejectable"] as? Bool) ?? false
        // Only treat BusProtocol == "Disk Image" as a disk image, never VirtualOrPhysical == "Virtual"
        // because Apple Silicon synthesized APFS containers report Internal=true and Virtual=Yes.
        let isDiskImage = (bus == "Disk Image") && !isInternal
        let content = (dict["Content"] as? String) ?? ""
        let isApfsContainer = content.lowercased().contains("apple_apfs") || (dict["APFSContainerReference"] != nil)
        let isSystemRuntimeDisk = isSystemRuntimeMountPath(dict["MountPoint"] as? String)
        let isProtected = isInternal || isApfsContainer || isSystemRuntimeDisk

        var volumes: [VolumeInfo] = []

        if includeVolumes {
            let recordsSnapshot = activeRecords ?? MountManager.shared.allRecordedMounts()
            let sysMountsSnapshot = activeSysMounts ?? Set(MountTable.entries().map { MountTable.canonicalPath($0.on) })

            if isWholeDisk {
                var partitionIds: [String]
                if let prefetched = prefetchedPartitionIDs {
                    partitionIds = prefetched
                } else {
                    partitionIds = []
                    if let listOutput = try? CommandRunner.run("/usr/sbin/diskutil", arguments: ["list", "-plist", cleanBsd]),
                       listOutput.isSuccess,
                       let listData = listOutput.stdout.data(using: .utf8),
                       let listPlist = try? PropertyListSerialization.propertyList(from: listData, format: nil) as? [String: Any],
                       let allDisks = listPlist["AllDisksAndPartitions"] as? [[String: Any]] {
                        for d in allDisks {
                            if let parts = d["Partitions"] as? [[String: Any]] {
                                for p in parts {
                                    if let pId = p["DeviceIdentifier"] as? String {
                                        partitionIds.append(pId)
                                    }
                                }
                            }
                        }
                    }
                }

                if !partitionIds.isEmpty {
                    for pBsd in partitionIds {
                        if let vol = inspectVolumeViaDiskutil(
                            bsdName: pBsd,
                            parentDisk: wholeDiskBsd,
                            activeRecords: recordsSnapshot,
                            activeSysMounts: sysMountsSnapshot
                        ) {
                            volumes.append(vol)
                        }
                    }
                } else {
                    let isPartitionScheme = content.lowercased().contains("partition_scheme")
                    if !isPartitionScheme {
                        if let vol = inspectVolumeViaDiskutil(
                            bsdName: cleanBsd,
                            parentDisk: wholeDiskBsd,
                            activeRecords: recordsSnapshot,
                            activeSysMounts: sysMountsSnapshot
                        ) {
                            volumes.append(vol)
                        }
                    }
                }
            } else {
                if let vol = inspectVolumeViaDiskutil(
                    bsdName: cleanBsd,
                    parentDisk: wholeDiskBsd,
                    activeRecords: recordsSnapshot,
                    activeSysMounts: sysMountsSnapshot
                ) {
                    volumes.append(vol)
                }
            }
        }

        return DiskInfo(
            bsdName: cleanBsd,
            size: size,
            name: mediaName,
            connection: bus,
            isInternal: isInternal,
            isRemovable: isRemovable,
            isEjectable: isEjectable,
            isDiskImage: isDiskImage,
            isProtected: isProtected,
            volumes: volumes
        )
    }

    /// Inspects a specific volume / partition
    public static func inspectVolume(bsdName: String, parentDisk: String? = nil) -> VolumeInfo? {
        let cleanBsd = cleanBSDName(bsdName)
        guard !cleanBsd.isEmpty else { return nil }

        #if canImport(IOKit) && canImport(DiskArbitration)
        if let desc = nativeDescription(for: cleanBsd) {
            return buildVolumeInfoFromDA(
                bsdName: cleanBsd,
                desc: desc,
                parentDisk: parentDisk,
                activeRecords: nil,
                activeSysMounts: nil
            )
        }
        #endif

        return inspectVolumeViaDiskutil(
            bsdName: cleanBsd,
            parentDisk: parentDisk,
            activeRecords: nil,
            activeSysMounts: nil
        )
    }

    private static func inspectVolumeViaDiskutil(
        bsdName: String,
        parentDisk: String?,
        activeRecords: [MountRecord]?,
        activeSysMounts: Set<String>?
    ) -> VolumeInfo? {
        let cleanBsd = cleanBSDName(bsdName)
        guard !cleanBsd.isEmpty,
              let infoResult = try? CommandRunner.run("/usr/sbin/diskutil", arguments: ["info", "-plist", cleanBsd]),
              infoResult.isSuccess,
              let data = infoResult.stdout.data(using: .utf8),
              let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            return nil
        }

        let wholeDiskBsd = parentDisk ?? (dict["ParentWholeDisk"] as? String) ?? extractWholeDiskBSDName(cleanBsd)
        let size = (dict["TotalSize"] as? UInt64) ?? UInt64((dict["Size"] as? Int64) ?? 0)
        let partType = dict["Content"] as? String
        let partUUID = dict["PartitionUUID"] as? String
        let rawSysMount = dict["MountPoint"] as? String
        let sysMount = (rawSysMount?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? rawSysMount : nil

        let devPath = "/dev/\(cleanBsd)"
        let probeResult = SuperblockProbe.probe(path: devPath)

        let fsKind: FileSystemKind
        let fsState: FileSystemState
        let label: String?
        let uuid: String?
        let isVerified: Bool

        if let probe = probeResult {
            fsKind = probe.fileSystem
            fsState = probe.state
            label = probe.label ?? (dict["VolumeName"] as? String)
            uuid = probe.uuid ?? (dict["VolumeUUID"] as? String)
            isVerified = true
        } else {
            let rawFs = (dict["FilesystemType"] as? String ?? dict["FilesystemName"] as? String ?? "")
            let content = (dict["Content"] as? String ?? "")
            fsKind = classifyFallbackFileSystem(rawFs: rawFs, content: content)
            fsState = .unknown
            label = dict["VolumeName"] as? String
            uuid = dict["VolumeUUID"] as? String
            isVerified = false
        }

        let fsInfo = FileSystemInfo(
            kind: fsKind,
            label: label,
            uuid: uuid,
            state: fsState,
            isVerified: isVerified
        )

        let recordsSnapshot = activeRecords ?? MountManager.shared.allRecordedMounts()
        let sysMountsSnapshot = activeSysMounts ?? Set(MountTable.entries().map { MountTable.canonicalPath($0.on) })
        let montMount = recordsSnapshot.first(where: { rec in
            let matchesBsd = rec.matchesDevice(cleanBsd)
            let stdMount = MountTable.canonicalPath(rec.mountPoint)
            return matchesBsd && sysMountsSnapshot.contains(stdMount)
        })?.mountPoint

        return VolumeInfo(
            bsdName: cleanBsd,
            wholeDiskBSDName: wholeDiskBsd,
            size: size,
            partitionType: partType,
            partitionUUID: partUUID,
            fileSystem: fsInfo,
            systemMountPoint: sysMount,
            montserratMountPoint: montMount
        )
    }
}
