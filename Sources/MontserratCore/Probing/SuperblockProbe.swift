import Foundation
import Darwin
import CLegacyFS

public struct ProbeResult: Sendable {
    public let fileSystem: FileSystemKind
    public let state: FileSystemState
    public let label: String?
    public let uuid: String?
    public let backupSuperblockBlock: UInt64?

    public init(
        fileSystem: FileSystemKind,
        state: FileSystemState = .unknown,
        label: String? = nil,
        uuid: String? = nil,
        backupSuperblockBlock: UInt64? = nil
    ) {
        self.fileSystem = fileSystem
        self.state = state
        self.label = label
        self.uuid = uuid
        self.backupSuperblockBlock = backupSuperblockBlock
    }
}

public protocol SuperblockReadable {
    func readBytes(offset: UInt64, length: Int) -> Data?
}

public struct DeviceReader: SuperblockReadable {
    private let fd: Int32
    private let alignment: Int

    public init?(path: String) {
        var openFd = Darwin.open(path, O_RDONLY)
        if openFd < 0 {
            let altPath: String
            if path.contains("/dev/rdisk") {
                altPath = path.replacingOccurrences(of: "/dev/rdisk", with: "/dev/disk")
            } else if path.contains("/dev/disk") {
                altPath = path.replacingOccurrences(of: "/dev/disk", with: "/dev/rdisk")
            } else {
                return nil
            }
            openFd = Darwin.open(altPath, O_RDONLY)
        }
        if openFd < 0 {
            return nil
        }
        self.fd = openFd

        var detectedAlign = 1
        var st = stat()
        if fstat(openFd, &st) == 0 {
            let ftype = st.st_mode & S_IFMT
            if ftype == S_IFCHR || ftype == S_IFBLK {
                // DKIOCGETBLOCKSIZE (0x40046418) and DKIOCGETPHYSICALBLOCKSIZE (0x4004644d)
                var blkSize: UInt32 = 0
                var physBlkSize: UInt32 = 0
                let dkGetBlockSize: UInt = 0x4004_6418
                let dkGetPhysBlockSize: UInt = 0x4004_644D
                _ = ioctl(openFd, dkGetBlockSize, &blkSize)
                _ = ioctl(openFd, dkGetPhysBlockSize, &physBlkSize)
                let chosen = max(Int(physBlkSize), Int(blkSize), 512)
                detectedAlign = (chosen > 0 && (chosen & (chosen - 1)) == 0) ? chosen : 4096
            }
        }
        self.alignment = detectedAlign
    }

    public func close() {
        Darwin.close(fd)
    }

    private func preadAll(offset: UInt64, buffer: UnsafeMutableRawPointer, length: Int) -> Int {
        var done = 0
        while done < length {
            let r = Darwin.pread(fd, buffer.advanced(by: done), length - done, off_t(offset) + off_t(done))
            if r < 0 {
                if errno == EINTR { continue }
                return -1
            }
            if r == 0 { break }
            done += r
        }
        return done
    }

    public func readBytes(offset: UInt64, length: Int) -> Data? {
        guard length >= 0 else { return nil }
        if length == 0 { return Data() }
        guard offset <= UInt64(Int.max), UInt64(length) <= UInt64(Int.max) - offset else { return nil }

        let uAlign = UInt64(max(alignment, 1))
        if alignment <= 1 || ((offset % uAlign) == 0 && (length % alignment) == 0) {
            var buffer = [UInt8](repeating: 0, count: length)
            let got = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return preadAll(offset: offset, buffer: base, length: length)
            }
            if got > 0 {
                return Data(buffer.prefix(got))
            }
            // Fall through to 4096-byte aligned bounce buffer if raw device rejected alignment (EINVAL).
            if got == 0 || errno != EINVAL {
                return nil
            }
        }

        let effectiveAlign = max(alignment, 4096)
        let effU = UInt64(effectiveAlign)
        let alignedStart = (offset / effU) * effU
        let end = offset + UInt64(length)
        let alignedEnd = ((end + effU - 1) / effU) * effU
        guard alignedEnd >= alignedStart,
              alignedEnd <= UInt64(Int.max),
              (alignedEnd - alignedStart) <= UInt64(Int.max) else {
            return nil
        }
        let alignedLength = Int(alignedEnd - alignedStart)
        var bounce = [UInt8](repeating: 0, count: alignedLength)
        let got = bounce.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return preadAll(offset: alignedStart, buffer: base, length: alignedLength)
        }
        let innerOff = Int(offset - alignedStart)
        guard got > innerOff else { return nil }
        let available = min(length, got - innerOff)
        return Data(bounce[innerOff..<(innerOff + available)])
    }
}

public enum SuperblockProbe {
    /// Probes the raw device or disk image file for known filesystem superblocks
    public static func probe(path: String) -> ProbeResult? {
        let normalized = DiskProbe.normalizeTargetPath(path)
        guard let reader = DeviceReader(path: normalized) else {
            return nil
        }
        defer { reader.close() }
        return probe(reader: PageCachedReader(base: reader))
    }

    internal final class PageCachedReader: SuperblockReadable {
        private let base: any SuperblockReadable
        private let pageSize: UInt64 = 4096
        private var pages: [UInt64: Data] = [:]

        init(base: any SuperblockReadable) {
            self.base = base
        }

        func readBytes(offset: UInt64, length: Int) -> Data? {
            guard length > 0 else { return Data() }
            let span = UInt64(length - 1)
            guard offset <= UInt64.max - span else { return nil }
            let end = offset + span
            let pageIdx = offset / pageSize
            if end / pageSize == pageIdx, pages.count < 32 {
                if let cached = pages[pageIdx] {
                    let localOff = Int(offset % pageSize)
                    if localOff + length <= cached.count {
                        return cached.subdata(in: localOff..<(localOff + length))
                    }
                    return nil
                }
                if let pageData = base.readBytes(offset: pageIdx * pageSize, length: Int(pageSize)) {
                    pages[pageIdx] = pageData
                    let localOff = Int(offset % pageSize)
                    if localOff + length <= pageData.count {
                        return pageData.subdata(in: localOff..<(localOff + length))
                    }
                    return nil
                }
            }
            return base.readBytes(offset: offset, length: length)
        }
    }

    /// Probes any byte-readable source (file descriptor, disk image, or FSKit block device resource).
    public static func probe(reader: any SuperblockReadable) -> ProbeResult? {
        // 1. Probe primary ext2/3/4 at offset 1024
        if let extResult = probeExtPrimary(reader: reader) {
            return extResult
        }

        // 2. Probe Btrfs at offset 64 KiB (65536)
        if let btrfsResult = probeBtrfs(reader: reader) {
            return btrfsResult
        }

        // 3. Probe XFS at offset 0
        if let xfsResult = probeXFS(reader: reader) {
            return xfsResult
        }

        // 4. Probe F2FS at offset 1024
        if let f2fsResult = probeF2FS(reader: reader) {
            return f2fsResult
        }

        // 5. Probe NTFS / ExFAT at sector 0
        if let fatNtfsResult = probeVBR(reader: reader) {
            return fatNtfsResult
        }

        // 6. Probe HFS+ / HFSX VolumeHeader at offset 1024
        if let hfspResult = probeHFSPlus(reader: reader) {
            return hfspResult
        }

        // 7. Probe legacy, archival, embedded filesystems, and storage containers via CLegacyFS
        if let legacyResult = probeLegacyFS(reader: reader) {
            return legacyResult
        }

        // 7. Secondary scan: Fall back to searching for ext backup superblocks
        // if no other filesystem primary boot signature was recognized
        if let extBackupResult = probeExtBackup(reader: reader) {
            return extBackupResult
        }

        return nil
    }

    // MARK: - ext2/3/4 Primary Probe
    private static func probeExtPrimary(reader: any SuperblockReadable) -> ProbeResult? {
        if let data = reader.readBytes(offset: 1024, length: 1024), data.count >= 1024 {
            let magic = UInt16(data[56]) | (UInt16(data[57]) << 8)
            if magic == 0xEF53 {
                let logBlockSize = UInt32(data[24]) | (UInt32(data[25]) << 8) | (UInt32(data[26]) << 16) | (UInt32(data[27]) << 24)
                guard logBlockSize <= 6 else {
                    return nil
                }
                return parseExtSuperblock(data: data, backupBlock: nil)
            }
        }
        return nil
    }

    // MARK: - ext2/3/4 Backup Superblock Fallback Probe
    private static func probeExtBackup(reader: any SuperblockReadable) -> ProbeResult? {
        let backupOffsets: [UInt64] = [
            33_554_432,
            134_217_728,
            402_653_184,
            8_389_632,
            25_166_848,
            100_663_296
        ]

        for offset in backupOffsets {
            if let bData = reader.readBytes(offset: offset, length: 1024), bData.count >= 1024 {
                let bMagic = UInt16(bData[56]) | (UInt16(bData[57]) << 8)
                if bMagic == 0xEF53 {
                    let logBlockSize = UInt32(bData[24]) |
                                       (UInt32(bData[25]) << 8) |
                                       (UInt32(bData[26]) << 16) |
                                       (UInt32(bData[27]) << 24)
                    guard logBlockSize <= 6 else { continue }
                    let blockSize: UInt64 = 1024 << UInt64(logBlockSize)
                    guard offset % blockSize == 0 else { continue }
                    let backupBlock = offset / blockSize
                    return parseExtSuperblock(data: bData, backupBlock: backupBlock)
                }
            }
        }

        return nil
    }

    private static func parseExtSuperblock(data: Data, backupBlock: UInt64?) -> ProbeResult {
        // State at offset 0x3A (58 dec): 1 = clean, 2 = errors
        let rawState = UInt16(data[58]) | (UInt16(data[59]) << 8)

        // Feature compat (0x5C) and incompat (0x60)
        let compat = UInt32(data[92]) | (UInt32(data[93]) << 8) | (UInt32(data[94]) << 16) | (UInt32(data[95]) << 24)
        let incompat = UInt32(data[96]) | (UInt32(data[97]) << 8) | (UInt32(data[98]) << 16) | (UInt32(data[99]) << 24)

        // Check journal recovery flag: EXT3_FEATURE_INCOMPAT_RECOVER (0x0004)
        var state: FileSystemState = .clean
        if backupBlock != nil {
            state = .backupSuperblockRecoverable
        } else if (incompat & 0x0004) != 0 {
            state = .needsRecovery
        } else if rawState != 1 {
            state = .needsCheck
        }

        // Determine ext2 vs ext3 vs ext4
        let fsKind: FileSystemKind
        if (incompat & (0x0040 | 0x0080 | 0x0200)) != 0 {
            fsKind = .ext4
        } else if (compat & 0x0004) != 0 {
            fsKind = .ext3
        } else {
            fsKind = .ext2
        }

        // UUID: 16 bytes at 0x68 (104 dec)
        let uuidData = data.subdata(in: 104..<120)
        let uuidString = formatUUID(uuidData)

        // Volume label: 16 bytes at 0x78 (120 dec)
        let labelData = data.subdata(in: 120..<136)
        let label = extractString(from: labelData)

        return ProbeResult(
            fileSystem: fsKind,
            state: state,
            label: label.isEmpty ? nil : label,
            uuid: uuidString,
            backupSuperblockBlock: backupBlock
        )
    }

    // MARK: - Btrfs Probe
    private static func probeBtrfs(reader: any SuperblockReadable) -> ProbeResult? {
        guard let data = reader.readBytes(offset: 65536, length: 4096), data.count >= 4096 else {
            return nil
        }

        // Magic: "_BHRfS_M" at offset 0x40 (64 dec)
        let magicData = data.subdata(in: 64..<72)
        guard let magicStr = String(data: magicData, encoding: .ascii), magicStr == "_BHRfS_M" else {
            return nil
        }

        // UUID: 16 bytes at offset 0x20 (32 dec)
        let uuidData = data.subdata(in: 32..<48)
        let uuidString = formatUUID(uuidData)

        // Label: 256 bytes at offset 0x12B (299 dec)
        let labelData = data.subdata(in: 299..<555)
        let label = extractString(from: labelData)

        return ProbeResult(
            fileSystem: .btrfs,
            state: .clean,
            label: label.isEmpty ? nil : label,
            uuid: uuidString
        )
    }

    // MARK: - XFS Probe
    private static func probeXFS(reader: any SuperblockReadable) -> ProbeResult? {
        guard let data = reader.readBytes(offset: 0, length: 512), data.count >= 512 else {
            return nil
        }

        // Magic: "XFSB" at offset 0
        let magic = String(data: data.subdata(in: 0..<4), encoding: .ascii)
        guard magic == "XFSB" else { return nil }

        let blockSize = (UInt32(data[4]) << 24) | (UInt32(data[5]) << 16) | (UInt32(data[6]) << 8) | UInt32(data[7])
        let sectSize = (UInt16(data[102]) << 8) | UInt16(data[103])
        if blockSize != 0 {
            guard blockSize >= 512, blockSize <= 65536, (blockSize & (blockSize - 1)) == 0 else {
                return nil
            }
        }
        if sectSize != 0 {
            guard sectSize >= 512, sectSize <= 32768, (sectSize & (sectSize - 1)) == 0 else {
                return nil
            }
        }

        // UUID: 16 bytes at offset 32
        let uuidData = data.subdata(in: 32..<48)
        let uuidString = formatUUID(uuidData)

        // Label: 12 bytes at offset 108
        let labelData = data.subdata(in: 108..<120)
        let label = extractString(from: labelData)

        return ProbeResult(
            fileSystem: .xfs,
            state: .clean,
            label: label.isEmpty ? nil : label,
            uuid: uuidString
        )
    }

    // MARK: - F2FS Probe
    private static func probeF2FS(reader: any SuperblockReadable) -> ProbeResult? {
        guard let data = reader.readBytes(offset: 1024, length: 640), data.count >= 512 else {
            return nil
        }

        // Magic at offset 0: 0xF2F52010 (little endian: 0x10, 0x20, 0xF5, 0xF2)
        guard data[0] == 0x10 && data[1] == 0x20 && data[2] == 0xF5 && data[3] == 0xF2 else {
            return nil
        }

        var uuidStr: String? = nil
        if data.count >= 124 {
            let u = formatUUID(data.subdata(in: 108..<124))
            if u != "00000000-0000-0000-0000-000000000000" {
                uuidStr = u
            }
        }
        var labelStr: String? = nil
        if data.count >= 636 {
            var u16: [UInt16] = []
            var pos = 124
            while pos + 1 < 636 {
                let code = UInt16(data[pos]) | (UInt16(data[pos + 1]) << 8)
                if code == 0 { break }
                u16.append(code)
                pos += 2
            }
            if !u16.isEmpty {
                let decoded = String(utf16CodeUnits: u16, count: u16.count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !decoded.isEmpty { labelStr = decoded }
            }
        }
        return ProbeResult(fileSystem: .f2fs, state: .clean, label: labelStr, uuid: uuidStr)
    }

    // MARK: - HFS+ / HFSX Probe
    private static func probeHFSPlus(reader: any SuperblockReadable) -> ProbeResult? {
        guard let vh = reader.readBytes(offset: 1024, length: 512), vh.count >= 512 else {
            return nil
        }
        let sig = (UInt16(vh[0]) << 8) | UInt16(vh[1])
        guard sig == 0x482B || sig == 0x4858 else { return nil } // 'H+' or 'HX'
        let blockSize = (UInt32(vh[40]) << 24) | (UInt32(vh[41]) << 16) | (UInt32(vh[42]) << 8) | UInt32(vh[43])
        guard blockSize >= 512 && (blockSize & (blockSize - 1)) == 0 else { return nil }

        let attrs = (UInt32(vh[4]) << 24) | (UInt32(vh[5]) << 16) | (UInt32(vh[6]) << 8) | UInt32(vh[7])
        let unmounted = (attrs == 0) || ((attrs & 0x00000100) != 0)
        let inconsistent = (attrs & 0x00000800) != 0
        let state: FileSystemState = inconsistent ? .needsCheck : (unmounted ? .clean : .needsRecovery)
        return ProbeResult(fileSystem: .hfsplus, state: state)
    }

    // MARK: - Volume Boot Record (NTFS, ExFAT, FAT)
    private static func probeVBR(reader: any SuperblockReadable) -> ProbeResult? {
        guard let data = reader.readBytes(offset: 0, length: 512), data.count >= 512 else {
            return nil
        }

        // Check NTFS: offset 3 has "NTFS    " and valid BPB sector/cluster geometry
        if let oem = String(data: data.subdata(in: 3..<11), encoding: .ascii), oem.hasPrefix("NTFS") {
            let bytesPerSector = UInt16(data[11]) | (UInt16(data[12]) << 8)
            let sectorsPerCluster = data[13]
            if bytesPerSector >= 512 && bytesPerSector <= 4096 &&
               (bytesPerSector & (bytesPerSector - 1)) == 0 &&
               sectorsPerCluster > 0 {
                return ProbeResult(fileSystem: .ntfs, state: .clean)
            }
        }

        // Check ExFAT: offset 3 has "EXFAT   " and valid boot signature 0x55AA
        if let oem = String(data: data.subdata(in: 3..<11), encoding: .ascii), oem.hasPrefix("EXFAT") {
            if data[510] == 0x55 && data[511] == 0xAA {
                return ProbeResult(fileSystem: .exfat, state: .clean)
            }
        }

        // Check FAT32 / FAT16 BPB with boot signature 0x55AA
        if data[510] == 0x55 && data[511] == 0xAA {
            let bytesPerSector = UInt16(data[11]) | (UInt16(data[12]) << 8)
            if bytesPerSector >= 512 && bytesPerSector <= 4096 && (bytesPerSector & (bytesPerSector - 1)) == 0 {
                if let fat32Type = String(data: data.subdata(in: 82..<90), encoding: .ascii), fat32Type.hasPrefix("FAT32") {
                    let label = extractString(from: data.subdata(in: 71..<82))
                    return ProbeResult(fileSystem: .fat32, state: .clean, label: (label.isEmpty || label == "NO NAME") ? nil : label)
                }
                if let fat16Type = String(data: data.subdata(in: 54..<62), encoding: .ascii), fat16Type.hasPrefix("FAT16") {
                    let label = extractString(from: data.subdata(in: 43..<54))
                    return ProbeResult(fileSystem: .fat16, state: .clean, label: (label.isEmpty || label == "NO NAME") ? nil : label)
                }
            }
        }

        return nil
    }

    // MARK: - CLegacyFS Multi-Format Superblock and Container Probe
    private final class LegacyProbeReaderBox {
        let reader: any SuperblockReadable
        init(reader: any SuperblockReadable) {
            self.reader = reader
        }
    }

    private static func probeLegacyFS(reader: any SuperblockReadable) -> ProbeResult? {
        let box = LegacyProbeReaderBox(reader: reader)
        let ctxPtr = Unmanaged.passUnretained(box).toOpaque()

        let readCallback: legacyfs_read_fn = { rawCtx, offset, length, buffer in
            guard let rawCtx, let buffer else { return EINVAL }
            if length == 0 { return 0 }
            let holder = Unmanaged<LegacyProbeReaderBox>.fromOpaque(rawCtx).takeUnretainedValue()
            guard let data = holder.reader.readBytes(offset: offset, length: length),
                  data.count == length else {
                return EIO
            }
            data.copyBytes(to: buffer.assumingMemoryBound(to: UInt8.self), count: length)
            return 0
        }

        var info = legacyfs_probe_info_t()
        let rc = legacyfs_probe_io(readCallback, ctxPtr, 0, &info)
        guard rc == 0 else { return nil }

        guard let fsKind = mapLegacyKind(info.kind) else { return nil }
        let label = withUnsafeBytes(of: info.label) { rawBuf -> String in
            let prefix = rawBuf.prefix(while: { $0 != 0 })
            return String(decoding: prefix, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let uuid = withUnsafeBytes(of: info.uuid) { rawBuf -> String in
            let prefix = rawBuf.prefix(while: { $0 != 0 })
            return String(decoding: prefix, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let state: FileSystemState = (info.needs_recovery != 0) ? .needsRecovery : .clean
        return ProbeResult(
            fileSystem: fsKind,
            state: state,
            label: label.isEmpty ? nil : label,
            uuid: uuid.isEmpty ? nil : uuid
        )
    }

    private static func mapLegacyKind(_ kind: legacyfs_kind_t) -> FileSystemKind? {
        switch kind {
        case LEGACYFS_KIND_REISERFS: return .reiserfs
        case LEGACYFS_KIND_MINIX: return .minix
        case LEGACYFS_KIND_CRAMFS: return .cramfs
        case LEGACYFS_KIND_ROMFS: return .romfs
        case LEGACYFS_KIND_ISO9660: return .iso9660
        case LEGACYFS_KIND_SQUASHFS: return .squashfs
        case LEGACYFS_KIND_EROFS: return .erofs
        case LEGACYFS_KIND_UFS: return .ufs
        case LEGACYFS_KIND_JFS: return .jfs
        case LEGACYFS_KIND_SYSV: return .sysv
        case LEGACYFS_KIND_REISER4: return .reiser4
        case LEGACYFS_KIND_BTRFS: return .btrfs
        case LEGACYFS_KIND_XFS: return .xfs
        case LEGACYFS_KIND_F2FS: return .f2fs
        case LEGACYFS_KIND_NILFS2: return .nilfs2
        case LEGACYFS_KIND_ZFS: return .zfs
        case LEGACYFS_KIND_GFS2: return .gfs2
        case LEGACYFS_KIND_OCFS2: return .ocfs2
        case LEGACYFS_KIND_BCACHEFS: return .bcachefs
        case LEGACYFS_KIND_BEFS: return .befs
        case LEGACYFS_KIND_HPFS: return .hpfs
        case LEGACYFS_KIND_AFFS: return .affs
        case LEGACYFS_KIND_HFS: return .hfs
        case LEGACYFS_KIND_UDF: return .udf
        case LEGACYFS_KIND_VMFS: return .vmfs
        case LEGACYFS_KIND_REFS: return .refs
        case LEGACYFS_KIND_WBFS: return .wbfs
        case LEGACYFS_KIND_FATX: return .fatx
        case LEGACYFS_KIND_QNX4: return .qnx4
        case LEGACYFS_KIND_QNX6: return .qnx6
        case LEGACYFS_KIND_JFFS2: return .jffs2
        case LEGACYFS_KIND_UBIFS: return .ubifs
        case LEGACYFS_KIND_LUKS1: return .luks1
        case LEGACYFS_KIND_LUKS2: return .luks2
        case LEGACYFS_KIND_LVM2: return .lvm2
        case LEGACYFS_KIND_LINUX_RAID: return .linuxRaid
        case LEGACYFS_KIND_LINUX_SWAP: return .linuxSwap
        default: return nil
        }
    }

    // MARK: - Helpers
    private static func formatUUID(_ data: Data) -> String {
        guard data.count == 16 else { return "" }
        return String(format: "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
                      data[0], data[1], data[2], data[3],
                      data[4], data[5],
                      data[6], data[7],
                      data[8], data[9],
                      data[10], data[11], data[12], data[13], data[14], data[15])
    }

    private static func extractString(from data: Data) -> String {
        let nullTerminated = data.prefix(while: { $0 != 0 })
        return String(data: nullTerminated, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}
