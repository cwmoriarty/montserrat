import Foundation
import CCowFS
#if canImport(Darwin)
import Darwin
#endif

public struct LUKSContainerInfo: Codable, Sendable {
    public let version: Int
    public let cipher: String
    public let cipherMode: String
    public let hashSpec: String
    public let payloadOffset: UInt64
    public let payloadBytes: UInt64
    public let sectorSize: UInt32
    public let keyBytes: UInt32
    public let activeSlots: Int
    public let uuid: String
    public let label: String?
}

public struct LVMLogicalVolumeInfo: Codable, Sendable, Identifiable {
    public var id: String { name }
    public let name: String
    public let sizeBytes: UInt64
    public let pvByteOffset: UInt64
    public let innerFileSystem: String?
    public let innerLabel: String?
}

public struct LVMVolumeGroupInfo: Codable, Sendable {
    public let vgName: String
    public let pvUUID: String
    public let extentBytes: UInt64
    public let logicalVolumes: [LVMLogicalVolumeInfo]
}

public struct MDRaidMemberInfo: Codable, Sendable {
    public let majorVersion: Int
    public let minorVersion: Int
    public let level: Int
    public let layout: UInt32
    public let raidDisks: UInt32
    public let deviceRole: UInt32
    public let chunkBytes: UInt32
    public let dataOffset: UInt64
    public let componentBytes: UInt64
    public let arrayBytes: UInt64
    public let setName: String
    public let setUUID: String
}

public struct UnlockedContainerSession: Codable, Sendable, Identifiable {
    public let id: String
    public let source: String
    public let containerKind: String
    public let volumeName: String
    public let mapperMountPoint: String
    public let virtualBlockPath: String
    public let pid: Int32
    public let readOnly: Bool
    public let innerFileSystem: String?
    public var mountedVolumePoint: String?
    public var innerMountError: String?

    public init(
        id: String,
        source: String,
        containerKind: String,
        volumeName: String,
        mapperMountPoint: String,
        virtualBlockPath: String,
        pid: Int32,
        readOnly: Bool,
        innerFileSystem: String?,
        mountedVolumePoint: String?,
        innerMountError: String? = nil
    ) {
        self.id = id
        self.source = source
        self.containerKind = containerKind
        self.volumeName = volumeName
        self.mapperMountPoint = mapperMountPoint
        self.virtualBlockPath = virtualBlockPath
        self.pid = pid
        self.readOnly = readOnly
        self.innerFileSystem = innerFileSystem
        self.mountedVolumePoint = mountedVolumePoint
        self.innerMountError = innerMountError
    }
}

private final class LUKSDecryptedReader: SuperblockReadable {
    let ctx: OpaquePointer
    let maxBytes: UInt64

    init(ctx: OpaquePointer) {
        self.ctx = ctx
        self.maxBytes = cowfs_luks_size(ctx)
    }

    func readBytes(offset: UInt64, length: Int) -> Data? {
        guard length > 0, offset + UInt64(length) <= maxBytes else { return nil }
        var buf = [UInt8](repeating: 0, count: length)
        let rc = cowfs_luks_pread(ctx, offset, length, &buf)
        guard rc == 0 else { return nil }
        return Data(buf)
    }
}

private struct OffsetSliceReader: SuperblockReadable {
    let baseReader: DeviceReader
    let baseOffset: UInt64
    let sliceBytes: UInt64

    func readBytes(offset: UInt64, length: Int) -> Data? {
        guard length > 0, offset + UInt64(length) <= sliceBytes else { return nil }
        return baseReader.readBytes(offset: baseOffset + offset, length: length)
    }
}

private final class MDRaidReader: SuperblockReadable {
    let raid: OpaquePointer
    let maxBytes: UInt64

    init(raid: OpaquePointer) {
        self.raid = raid
        self.maxBytes = cowfs_mdraid_size(raid)
    }

    func readBytes(offset: UInt64, length: Int) -> Data? {
        guard length > 0, offset + UInt64(length) <= maxBytes else { return nil }
        var buf = [UInt8](repeating: 0, count: length)
        let rc = cowfs_mdraid_pread(raid, offset, length, &buf)
        guard rc == 0 else { return nil }
        return Data(buf)
    }
}

private final class LVMLogicalVolumeReader: SuperblockReadable {
    let lv: OpaquePointer
    let maxBytes: UInt64

    init(lv: OpaquePointer) {
        self.lv = lv
        self.maxBytes = cowfs_lvm_lv_size(lv)
    }

    func readBytes(offset: UInt64, length: Int) -> Data? {
        guard length > 0, offset + UInt64(length) <= maxBytes else { return nil }
        var buf = [UInt8](repeating: 0, count: length)
        let rc = cowfs_lvm_lv_pread(lv, offset, length, &buf)
        guard rc == 0 else { return nil }
        return Data(buf)
    }
}

public final class ContainerManager: @unchecked Sendable {
    public static let shared = ContainerManager()

    private let stateDir: URL
    private let additionalReadOnlyStateDirs: [URL]
    private let lock = NSLock()

    public init(stateDir: URL? = nil, additionalReadOnlyStateDirs: [URL]? = nil) {
        if let stateDir {
            self.stateDir = stateDir
            self.additionalReadOnlyStateDirs = additionalReadOnlyStateDirs ?? []
            try? FileManager.default.createDirectory(at: stateDir, withIntermediateDirectories: true)
        } else if PrivilegeManager.isRoot {
            let preferred = MountManager.systemStateDir
            if (try? FileManager.default.createDirectory(at: preferred, withIntermediateDirectories: true)) != nil {
                #if canImport(Darwin)
                Darwin.chmod(preferred.path, 0o755)
                #endif
                self.stateDir = preferred
            } else {
                let fallback = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".montserrat", isDirectory: true)
                try? FileManager.default.createDirectory(at: fallback, withIntermediateDirectories: true)
                self.stateDir = fallback
            }
            self.additionalReadOnlyStateDirs = additionalReadOnlyStateDirs ?? []
        } else {
            let userDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".montserrat", isDirectory: true)
            try? FileManager.default.createDirectory(at: userDir, withIntermediateDirectories: true)
            self.stateDir = userDir
            self.additionalReadOnlyStateDirs = additionalReadOnlyStateDirs ?? [MountManager.systemStateDir]
        }
    }

    private var sessionsFileURL: URL {
        stateDir.appendingPathComponent("containers.json")
    }

    // MARK: - LUKS1 / LUKS2 Inspection & Unlock
    public func inspectLUKS(target: String) throws -> LUKSContainerInfo {
        var cInfo = cowfs_luks_info_t()
        let rc = target.withCString { cowfs_luks_probe($0, &cInfo) }
        guard rc == 0 else {
            throw MontserratError.unsupportedFileSystem("Target \(target) does not contain a valid LUKS1 or LUKS2 header.")
        }

        let cipher = withUnsafeBytes(of: cInfo.cipher) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let mode = withUnsafeBytes(of: cInfo.cipher_mode) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let hash = withUnsafeBytes(of: cInfo.hash_spec) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let uuid = withUnsafeBytes(of: cInfo.uuid) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let label = withUnsafeBytes(of: cInfo.label) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }

        return LUKSContainerInfo(
            version: Int(cInfo.version),
            cipher: cipher,
            cipherMode: mode,
            hashSpec: hash,
            payloadOffset: cInfo.payload_offset,
            payloadBytes: cInfo.payload_bytes,
            sectorSize: cInfo.sector_size,
            keyBytes: cInfo.key_bytes,
            activeSlots: Int(cInfo.active_slots),
            uuid: uuid,
            label: label.isEmpty ? nil : label
        )
    }

    public func formatLUKS(target: String, passphrase: String, label: String = "", totalBytesIfFile: UInt64 = 0) throws {
        let normalizedTarget = DiskProbe.normalizeTargetPath(target)
        if DiskProbe.isDevicePath(normalizedTarget) {
            _ = try SafetyPolicy.validateBlockDevice(target: normalizedTarget)
        }
        let rc = normalizedTarget.withCString { cTarget in
            passphrase.withCString { cPass in
                label.withCString { cLabel in
                    cowfs_luks_format(cTarget, cPass, cLabel, totalBytesIfFile)
                }
            }
        }
        guard rc == 0 else {
            throw MontserratError.commandFailed("luks format", exitCode: 1, output: String(cString: strerror(-rc)))
        }
    }

    /// Unlocks a LUKS1/LUKS2 container in-process to verify the passphrase and inspect the inner superblock.
    public func probeUnlockedLUKSPayload(target: String, passphrase: String) throws -> ProbeResult? {
        #if canImport(Darwin)
        if Darwin.access(target, R_OK) != 0 {
            let err = errno
            if err == EACCES || err == EPERM {
                throw MontserratError.mountFailed(
                    target,
                    details: "Permission denied reading \(target). Administrator privileges are required."
                )
            }
        }
        #endif
        var ctx: OpaquePointer?
        let rc = target.withCString { cTarget in
            passphrase.withCString { cPass in
                cowfs_luks_unlock(cTarget, cPass, 1, &ctx)
            }
        }
        if rc == -EACCES {
            throw MontserratError.mountFailed(target, details: "Invalid LUKS passphrase.")
        }
        if rc == -ENOTSUP {
            throw MontserratError.unsupportedFileSystem("LUKS container uses an unsupported KDF or cipher (PBKDF2, Argon2id, and Argon2i with AES-XTS-Plain64 supported natively).")
        }
        guard rc == 0, let validCtx = ctx else {
            throw MontserratError.mountFailed(target, details: "LUKS unlock failed: \(String(cString: strerror(-rc)))")
        }
        defer { cowfs_luks_close(validCtx) }
        return SuperblockProbe.probe(reader: LUKSDecryptedReader(ctx: validCtx))
    }

    /// Unlocks a LUKS container via `montserrat-mapper` and optionally mounts the inner filesystem.
    public func unlockLUKS(
        target: String,
        passphrase: String,
        readOnly: Bool = true,
        mountInnerVolume: Bool = true
    ) throws -> UnlockedContainerSession {
        let target = DiskProbe.normalizeTargetPath(target)
        if DiskProbe.isDevicePath(target) {
            _ = try SafetyPolicy.validateBlockDevice(target: target)
        }

        // Verify passphrase and probe inner filesystem before spawning mapper
        let innerProbe = try probeUnlockedLUKSPayload(target: target, passphrase: passphrase)

        guard EngineRegistry.isFuseTInstalled() else {
            throw MontserratError.fuseTNotInstalled
        }
        guard let mapperBin = EngineRegistry.findBinary("montserrat-mapper") else {
            throw MontserratError.engineNotFound("montserrat-mapper")
        }

        let info = try inspectLUKS(target: target)
        let shortID = String((info.uuid.isEmpty ? UUID().uuidString : info.uuid).prefix(8))
        let mapperBase = stateDir.appendingPathComponent("mapper/luks-\(shortID)", isDirectory: true)
        try FileManager.default.createDirectory(at: mapperBase, withIntermediateDirectories: true)

        let owner = MountManager.defaultConsoleOwner()
        var args = ["-f", "--mode", "luks", "--uid", "\(owner.uid)", "--gid", "\(owner.gid)"]
        if readOnly { args.append("--ro") }
        args.append(contentsOf: [target, mapperBase.path])

        let logFileURL = stateDir.appendingPathComponent("mapper-luks-\(shortID).log")
        FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
        let logFH = try? FileHandle(forWritingTo: logFileURL)

        let stdinPipe = Pipe()
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: mapperBin)
        proc.arguments = args
        proc.standardInput = stdinPipe
        proc.standardOutput = logFH ?? FileHandle.nullDevice
        proc.standardError = logFH ?? FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            try? logFH?.close()
            try? FileManager.default.removeItem(at: mapperBase)
            throw MontserratError.mountFailed(target, details: error.localizedDescription)
        }
        try? logFH?.close()
        if let passData = (passphrase + "\n").data(using: .utf8) {
            try? stdinPipe.fileHandleForWriting.write(contentsOf: passData)
        }
        try? stdinPipe.fileHandleForWriting.close()

        let virtualPath = mapperBase.appendingPathComponent("volume.raw").path
        let deadline = Date().addingTimeInterval(15.0)
        var ready = false
        var pollDelay: TimeInterval = 0.01
        while Date() < deadline {
            if MountTable.isMountPoint(mapperBase.path) && FileManager.default.fileExists(atPath: virtualPath) {
                ready = true
                break
            }
            if !proc.isRunning {
                break
            }
            Thread.sleep(forTimeInterval: pollDelay)
            pollDelay = min(pollDelay * 2.0, 0.15)
        }

        guard ready else {
            Self.terminateProcessBounded(proc)
            try? FileManager.default.removeItem(at: mapperBase)
            let suffix = Self.readMapperLogTail(at: logFileURL)
            throw MontserratError.mountFailed(target, details: "Failed to expose decrypted LUKS block device.\(suffix)")
        }

        var session = UnlockedContainerSession(
            id: "luks-\(shortID)",
            source: target,
            containerKind: "LUKS\(info.version)",
            volumeName: info.label ?? "LUKS-\(shortID)",
            mapperMountPoint: mapperBase.path,
            virtualBlockPath: virtualPath,
            pid: proc.processIdentifier,
            readOnly: readOnly,
            innerFileSystem: innerProbe?.fileSystem.displayName,
            mountedVolumePoint: nil
        )

        if mountInnerVolume, let inner = innerProbe, inner.fileSystem.isMountableByMontserrat {
            let mntReq = MountRequest(target: virtualPath, readOnly: readOnly || inner.fileSystem.isReadOnlySupported)
            do {
                let mntRec = try MountManager.shared.mount(mntReq)
                session.mountedVolumePoint = mntRec.mountPoint
            } catch {
                session.innerMountError = error.localizedDescription
            }
        }

        saveSession(session)
        return session
    }

    // MARK: - LVM2 Volume Group Scan & Activation
    public func scanLVM2(target: String) throws -> LVMVolumeGroupInfo {
        var cVg = cowfs_lvm_vg_info_t()
        let rc = target.withCString { cowfs_lvm_scan($0, &cVg) }
        guard rc == 0 else {
            throw MontserratError.unsupportedFileSystem("Target \(target) does not contain a valid LVM2 physical volume label.")
        }

        let vgName = withUnsafeBytes(of: cVg.vg_name) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let pvUUID = withUnsafeBytes(of: cVg.pv_uuid) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }

        let devReader = DeviceReader(path: target)
        defer { devReader?.close() }

        var lvs: [LVMLogicalVolumeInfo] = []
        let count = Int(min(cVg.lv_count, 16))
        withUnsafePointer(to: &cVg.lvs) { tuplePtr in
            let base = UnsafeRawPointer(tuplePtr).assumingMemoryBound(to: cowfs_lvm_lv_t.self)
            for i in 0..<count {
                let item = base[i]
                let lvName = withUnsafeBytes(of: item.name) { raw in
                    String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
                }
                var innerFS: String? = nil
                var innerLabel: String? = nil
                if let devReader {
                    let slice = OffsetSliceReader(baseReader: devReader, baseOffset: item.pv_byte_offset, sliceBytes: item.size_bytes)
                    if let probed = SuperblockProbe.probe(reader: slice) {
                        innerFS = probed.fileSystem.displayName
                        innerLabel = probed.label
                    }
                }
                lvs.append(LVMLogicalVolumeInfo(
                    name: lvName,
                    sizeBytes: item.size_bytes,
                    pvByteOffset: item.pv_byte_offset,
                    innerFileSystem: innerFS,
                    innerLabel: innerLabel
                ))
            }
        }

        return LVMVolumeGroupInfo(
            vgName: vgName,
            pvUUID: pvUUID,
            extentBytes: cVg.extent_bytes,
            logicalVolumes: lvs
        )
    }

    public func activateLVM2(
        target: String,
        lvName: String? = nil,
        readOnly: Bool = true,
        mountVolumes: Bool = true
    ) throws -> [UnlockedContainerSession] {
        let target = DiskProbe.normalizeTargetPath(target)
        if DiskProbe.isDevicePath(target) {
            _ = try SafetyPolicy.validateBlockDevice(target: target)
        }

        let vg = try scanLVM2(target: target)
        let selectedLVs = vg.logicalVolumes.filter { lvName == nil || $0.name == lvName }
        guard !selectedLVs.isEmpty else {
            throw MontserratError.diskNotFound("No matching logical volumes found in volume group '\(vg.vgName)'.")
        }

        guard EngineRegistry.isFuseTInstalled() else {
            throw MontserratError.fuseTNotInstalled
        }
        guard let mapperBin = EngineRegistry.findBinary("montserrat-mapper") else {
            throw MontserratError.engineNotFound("montserrat-mapper")
        }

        let owner = MountManager.defaultConsoleOwner()
        var activated: [UnlockedContainerSession] = []
        var lastMapperError: String? = nil

        for lv in selectedLVs {
            let sessionID = "lvm-\(vg.vgName)-\(lv.name)"
            let mapperBase = stateDir.appendingPathComponent("mapper/\(sessionID)", isDirectory: true)
            try FileManager.default.createDirectory(at: mapperBase, withIntermediateDirectories: true)

            let rawFileName = "\(lv.name).raw"
            var args = [
                "-f", "--mode", "lvm",
                "--offset", "\(lv.pvByteOffset)",
                "--size", "\(lv.sizeBytes)",
                "--name", rawFileName,
                "--uid", "\(owner.uid)",
                "--gid", "\(owner.gid)"
            ]
            if readOnly { args.append("--ro") }
            args.append(contentsOf: [target, mapperBase.path])

            let logFileURL = stateDir.appendingPathComponent("mapper-\(sessionID).log")
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
            let logFH = try? FileHandle(forWritingTo: logFileURL)

            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: mapperBin)
            proc.arguments = args
            proc.standardInput = FileHandle.nullDevice
            proc.standardOutput = logFH ?? FileHandle.nullDevice
            proc.standardError = logFH ?? FileHandle.nullDevice
            do {
                try proc.run()
            } catch {
                try? logFH?.close()
                try? FileManager.default.removeItem(at: mapperBase)
                lastMapperError = error.localizedDescription
                continue
            }
            try? logFH?.close()

            let virtualPath = mapperBase.appendingPathComponent(rawFileName).path
            let deadline = Date().addingTimeInterval(15.0)
            var ready = false
            var pollDelay: TimeInterval = 0.01
            while Date() < deadline {
                if MountTable.isMountPoint(mapperBase.path) && FileManager.default.fileExists(atPath: virtualPath) {
                    ready = true
                    break
                }
                if !proc.isRunning { break }
                Thread.sleep(forTimeInterval: pollDelay)
                pollDelay = min(pollDelay * 2.0, 0.15)
            }
            guard ready else {
                Self.terminateProcessBounded(proc)
                try? FileManager.default.removeItem(at: mapperBase)
                let suffix = Self.readMapperLogTail(at: logFileURL)
                lastMapperError = "Failed to activate LV '\(lv.name)'.\(suffix)"
                continue
            }

            var session = UnlockedContainerSession(
                id: sessionID,
                source: target,
                containerKind: "LVM2",
                volumeName: "\(vg.vgName)/\(lv.name)",
                mapperMountPoint: mapperBase.path,
                virtualBlockPath: virtualPath,
                pid: proc.processIdentifier,
                readOnly: readOnly,
                innerFileSystem: lv.innerFileSystem,
                mountedVolumePoint: nil
            )

            if mountVolumes, let innerProbe = SuperblockProbe.probe(path: virtualPath), innerProbe.fileSystem.isMountableByMontserrat {
                let req = MountRequest(target: virtualPath, readOnly: readOnly || innerProbe.fileSystem.isReadOnlySupported)
                do {
                    let rec = try MountManager.shared.mount(req)
                    session.mountedVolumePoint = rec.mountPoint
                } catch {
                    session.innerMountError = error.localizedDescription
                }
            }

            saveSession(session)
            activated.append(session)
        }

        if activated.isEmpty, let lastMapperError {
            throw MontserratError.mountFailed(target, details: lastMapperError)
        }

        return activated
    }

    /// Assembles a linear or striped LVM2 Logical Volume spanning one or multiple Physical Volumes (`pvPaths`).
    public func activateMultiPVLVM2(
        pvPaths: [String],
        lvName: String? = nil,
        readOnly: Bool = true,
        mountVolumes: Bool = true
    ) throws -> UnlockedContainerSession {
        guard !pvPaths.isEmpty else {
            throw MontserratError.diskNotFound("At least one LVM2 physical volume path is required.")
        }
        let pvPaths = pvPaths.map { DiskProbe.normalizeTargetPath($0) }
        for pv in pvPaths where DiskProbe.isDevicePath(pv) {
            _ = try SafetyPolicy.validateBlockDevice(target: pv)
        }

        // Verify assembly and probe inner superblock in-process first
        let cStrings = pvPaths.map { strdup($0) }
        defer { cStrings.forEach { if let p = $0 { free(p) } } }
        let constPtrs: [UnsafePointer<CChar>?] = cStrings.map { UnsafePointer($0) }

        var lvCtx: OpaquePointer?
        let openRC: Int32 = constPtrs.withUnsafeBufferPointer { buf in
            if let lvName, !lvName.isEmpty {
                return lvName.withCString { cLv in
                    cowfs_lvm_open_lv(buf.baseAddress, pvPaths.count, cLv, 1, &lvCtx)
                }
            } else {
                return cowfs_lvm_open_lv(buf.baseAddress, pvPaths.count, nil, 1, &lvCtx)
            }
        }
        guard openRC == 0, let validLV = lvCtx else {
            throw MontserratError.mountFailed(pvPaths.joined(separator: ","), details: "Multi-PV LVM2 assembly failed: \(String(cString: strerror(-openRC)))")
        }
        let resolvedLVName = String(cString: cowfs_lvm_lv_name(validLV))
        let innerProbe = SuperblockProbe.probe(reader: LVMLogicalVolumeReader(lv: validLV))
        cowfs_lvm_close_lv(validLV)

        guard EngineRegistry.isFuseTInstalled() else {
            throw MontserratError.fuseTNotInstalled
        }
        guard let mapperBin = EngineRegistry.findBinary("montserrat-mapper") else {
            throw MontserratError.engineNotFound("montserrat-mapper")
        }

        let vg = try scanLVM2(target: pvPaths[0])
        let sessionID = "lvm-\(vg.vgName)-\(resolvedLVName)"
        let mapperBase = stateDir.appendingPathComponent("mapper/\(sessionID)", isDirectory: true)
        try FileManager.default.createDirectory(at: mapperBase, withIntermediateDirectories: true)

        let owner = MountManager.defaultConsoleOwner()
        let rawFileName = "\(resolvedLVName).raw"
        var args = [
            "-f", "--mode", "lvm",
            "--lv", resolvedLVName,
            "--name", rawFileName,
            "--uid", "\(owner.uid)",
            "--gid", "\(owner.gid)"
        ]
        if readOnly { args.append("--ro") }
        args.append(contentsOf: pvPaths)
        args.append(mapperBase.path)

        let logFileURL = stateDir.appendingPathComponent("mapper-\(sessionID).log")
        FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
        let logFH = try? FileHandle(forWritingTo: logFileURL)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: mapperBin)
        proc.arguments = args
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = logFH ?? FileHandle.nullDevice
        proc.standardError = logFH ?? FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            try? logFH?.close()
            try? FileManager.default.removeItem(at: mapperBase)
            throw MontserratError.mountFailed(pvPaths[0], details: error.localizedDescription)
        }
        try? logFH?.close()

        let virtualPath = mapperBase.appendingPathComponent(rawFileName).path
        let deadline = Date().addingTimeInterval(15.0)
        var ready = false
        var pollDelay: TimeInterval = 0.01
        while Date() < deadline {
            if MountTable.isMountPoint(mapperBase.path) && FileManager.default.fileExists(atPath: virtualPath) {
                ready = true
                break
            }
            if !proc.isRunning { break }
            Thread.sleep(forTimeInterval: pollDelay)
            pollDelay = min(pollDelay * 2.0, 0.15)
        }
        guard ready else {
            Self.terminateProcessBounded(proc)
            try? FileManager.default.removeItem(at: mapperBase)
            let suffix = Self.readMapperLogTail(at: logFileURL)
            throw MontserratError.mountFailed(pvPaths[0], details: "Failed to start multi-PV LVM2 mapper.\(suffix)")
        }

        var session = UnlockedContainerSession(
            id: sessionID,
            source: pvPaths.joined(separator: ","),
            containerKind: "LVM2 (\(pvPaths.count) PV)",
            volumeName: "\(vg.vgName)/\(resolvedLVName)",
            mapperMountPoint: mapperBase.path,
            virtualBlockPath: virtualPath,
            pid: proc.processIdentifier,
            readOnly: readOnly,
            innerFileSystem: innerProbe?.fileSystem.displayName,
            mountedVolumePoint: nil
        )

        if mountVolumes, let inner = innerProbe, inner.fileSystem.isMountableByMontserrat {
            let req = MountRequest(target: virtualPath, readOnly: readOnly || inner.fileSystem.isReadOnlySupported)
            do {
                let rec = try MountManager.shared.mount(req)
                session.mountedVolumePoint = rec.mountPoint
            } catch {
                session.innerMountError = error.localizedDescription
            }
        }
        saveSession(session)
        return session
    }

    // MARK: - Linux mdadm Software RAID-0 / RAID-1 / RAID-5 Assembly
    public func inspectRAIDMember(target: String) throws -> MDRaidMemberInfo {
        var cInfo = cowfs_mdraid_member_info_t()
        let rc = target.withCString { cowfs_mdraid_probe($0, &cInfo) }
        guard rc == 0 else {
            throw MontserratError.unsupportedFileSystem("Target \(target) does not contain a recognized Linux mdadm RAID superblock.")
        }
        let setName = withUnsafeBytes(of: cInfo.set_name) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        let setUUID = withUnsafeBytes(of: cInfo.set_uuid) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return MDRaidMemberInfo(
            majorVersion: Int(cInfo.major_ver),
            minorVersion: Int(cInfo.minor_ver),
            level: Int(cInfo.level),
            layout: cInfo.layout,
            raidDisks: cInfo.raid_disks,
            deviceRole: cInfo.dev_role,
            chunkBytes: cInfo.chunk_bytes,
            dataOffset: cInfo.data_offset,
            componentBytes: cInfo.component_bytes,
            arrayBytes: cInfo.array_bytes,
            setName: setName.isEmpty ? "md0" : setName,
            setUUID: setUUID
        )
    }

    /// Probes the inner filesystem of an assembled (or single-disk degraded) Linux mdadm RAID-0/1/5 array in-process.
    public func probeAssembledRAID(memberPaths: [String]) throws -> (level: Int, degraded: Bool, setName: String, setUUID: String, innerProbe: ProbeResult?) {
        let cStrings = memberPaths.map { strdup($0) }
        defer { cStrings.forEach { if let p = $0 { free(p) } } }
        let constPtrs: [UnsafePointer<CChar>?] = cStrings.map { UnsafePointer($0) }

        var raidPtr: OpaquePointer?
        let rc = constPtrs.withUnsafeBufferPointer { buf in
            cowfs_mdraid_assemble(buf.baseAddress, memberPaths.count, &raidPtr)
        }
        guard rc == 0, let raid = raidPtr else {
            throw MontserratError.mountFailed(memberPaths.joined(separator: ","), details: "mdadm RAID assembly failed: \(String(cString: strerror(-rc)))")
        }
        defer { cowfs_mdraid_close(raid) }

        let level = Int(cowfs_mdraid_level(raid))
        let degraded = cowfs_mdraid_degraded(raid) != 0
        let name = String(cString: cowfs_mdraid_name(raid))
        let memberInfo = try? inspectRAIDMember(target: memberPaths[0])
        let probe = SuperblockProbe.probe(reader: MDRaidReader(raid: raid))
        return (level, degraded, name, memberInfo?.setUUID ?? "", probe)
    }

    public func assembleRAID(memberPaths: [String], mountInnerVolume: Bool = true) throws -> UnlockedContainerSession {
        guard !memberPaths.isEmpty else {
            throw MontserratError.diskNotFound("Provide at least one Linux RAID member partition.")
        }
        let memberPaths = memberPaths.map { DiskProbe.normalizeTargetPath($0) }
        for m in memberPaths where DiskProbe.isDevicePath(m) {
            _ = try SafetyPolicy.validateBlockDevice(target: m)
        }

        let summary = try probeAssembledRAID(memberPaths: memberPaths)

        guard EngineRegistry.isFuseTInstalled() else {
            throw MontserratError.fuseTNotInstalled
        }
        guard let mapperBin = EngineRegistry.findBinary("montserrat-mapper") else {
            throw MontserratError.engineNotFound("montserrat-mapper")
        }

        let shortID = String((summary.setUUID.isEmpty ? UUID().uuidString : summary.setUUID).prefix(8))
        let sessionID = "raid-\(shortID)"
        let mapperBase = stateDir.appendingPathComponent("mapper/\(sessionID)", isDirectory: true)
        try FileManager.default.createDirectory(at: mapperBase, withIntermediateDirectories: true)

        let owner = MountManager.defaultConsoleOwner()
        let rawName = "md_raid\(summary.level).raw"
        var args = ["-f", "--mode", "raid", "--ro", "--name", rawName, "--uid", "\(owner.uid)", "--gid", "\(owner.gid)"]
        args.append(contentsOf: memberPaths)
        args.append(mapperBase.path)

        let logFileURL = stateDir.appendingPathComponent("mapper-\(sessionID).log")
        FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
        let logFH = try? FileHandle(forWritingTo: logFileURL)

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: mapperBin)
        proc.arguments = args
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = logFH ?? FileHandle.nullDevice
        proc.standardError = logFH ?? FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            try? logFH?.close()
            try? FileManager.default.removeItem(at: mapperBase)
            throw MontserratError.mountFailed(memberPaths[0], details: error.localizedDescription)
        }
        try? logFH?.close()

        let virtualPath = mapperBase.appendingPathComponent(rawName).path
        let deadline = Date().addingTimeInterval(15.0)
        var ready = false
        var pollDelay: TimeInterval = 0.01
        while Date() < deadline {
            if MountTable.isMountPoint(mapperBase.path) && FileManager.default.fileExists(atPath: virtualPath) {
                ready = true
                break
            }
            if !proc.isRunning { break }
            Thread.sleep(forTimeInterval: pollDelay)
            pollDelay = min(pollDelay * 2.0, 0.15)
        }
        guard ready else {
            Self.terminateProcessBounded(proc)
            try? FileManager.default.removeItem(at: mapperBase)
            let suffix = Self.readMapperLogTail(at: logFileURL)
            throw MontserratError.mountFailed(memberPaths[0], details: "Failed to start mdadm RAID mapper.\(suffix)")
        }

        let kindTag = summary.degraded ? "RAID-\(summary.level) (Degraded)" : "RAID-\(summary.level)"
        var session = UnlockedContainerSession(
            id: sessionID,
            source: memberPaths.joined(separator: ","),
            containerKind: kindTag,
            volumeName: summary.setName,
            mapperMountPoint: mapperBase.path,
            virtualBlockPath: virtualPath,
            pid: proc.processIdentifier,
            readOnly: true,
            innerFileSystem: summary.innerProbe?.fileSystem.displayName,
            mountedVolumePoint: nil
        )

        if mountInnerVolume, let inner = summary.innerProbe, inner.fileSystem.isMountableByMontserrat {
            let req = MountRequest(target: virtualPath, readOnly: true)
            do {
                let rec = try MountManager.shared.mount(req)
                session.mountedVolumePoint = rec.mountPoint
            } catch {
                session.innerMountError = error.localizedDescription
            }
        }
        saveSession(session)
        return session
    }

    /// Terminates a child process with a bounded SIGTERM -> SIGKILL escalation so helpers never hang.
    public static func terminateProcessBounded(_ proc: Process, timeout: TimeInterval = 2.0) {
        guard proc.isRunning else { return }
        let pid = proc.processIdentifier
        proc.terminate()
        let deadline = Date().addingTimeInterval(timeout)
        while proc.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning && pid > 1 {
            #if canImport(Darwin)
            kill(pid, SIGKILL)
            #endif
        }
    }

    internal static func readMapperLogTail(at url: URL, maxChars: Int = 400) -> String {
        guard let raw = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let tail = trimmed.count > maxChars ? String(trimmed.suffix(maxChars)) : trimmed
        return " Log: \(tail)"
    }

    public func registerExternalSession(_ session: UnlockedContainerSession) {
        saveSession(session)
    }

    // MARK: - Lock / Deactivate Sessions
    private func decodeSessions(at fileURL: URL) -> [UnlockedContainerSession] {
        guard let data = try? Data(contentsOf: fileURL),
              let list = try? JSONDecoder().decode([UnlockedContainerSession].self, from: data) else {
            return []
        }
        return list
    }

    public func activeSessions() -> [UnlockedContainerSession] {
        lock.lock()
        var combined = decodeSessions(at: sessionsFileURL)
        var seenIDs = Set(combined.map { $0.id })
        var seenMounts = Set(combined.map { MountTable.canonicalPath($0.mapperMountPoint) })
        for dir in additionalReadOnlyStateDirs {
            let fileURL = dir.appendingPathComponent("containers.json")
            for session in decodeSessions(at: fileURL) {
                let canonMount = MountTable.canonicalPath(session.mapperMountPoint)
                if !seenIDs.contains(session.id) && !seenMounts.contains(canonMount) {
                    combined.append(session)
                    seenIDs.insert(session.id)
                    seenMounts.insert(canonMount)
                }
            }
        }
        lock.unlock()

        let sysMounts = Set(MountTable.entries().map { MountTable.canonicalPath($0.on) })
        return combined.filter { sysMounts.contains(MountTable.canonicalPath($0.mapperMountPoint)) }
    }

    public func closeContainer(targetOrID: String) throws {
        let active = activeSessions()
        let matches = active.filter {
            $0.id == targetOrID ||
            $0.source == targetOrID ||
            $0.mapperMountPoint == targetOrID ||
            $0.virtualBlockPath == targetOrID
        }
        guard !matches.isEmpty else {
            throw MontserratError.diskNotFound("No active unlocked LUKS or LVM2 container matches '\(targetOrID)'.")
        }

        for session in matches {
            let canonMapper = MountTable.canonicalPath(session.mapperMountPoint)
            let canonInner = session.mountedVolumePoint.map { MountTable.canonicalPath($0) }

            // 1. Flush and unmount inner filesystem mount cleanly before forced fallback
            if let innerMount = session.mountedVolumePoint {
                SyncManager.shared.flushBarrier(mountPoint: innerMount)
                if (try? MountManager.shared.unmount(target: innerMount, force: false)) == nil {
                    try? MountManager.shared.unmount(target: innerMount, force: true)
                }
            } else if session.virtualBlockPath != session.source {
                if (try? MountManager.shared.unmount(target: session.virtualBlockPath, force: false)) == nil {
                    try? MountManager.shared.unmount(target: session.virtualBlockPath, force: true)
                }
            }

            // 2. Unmount mapper mount point cleanly first (skip if already unmounted as innerMount)
            if MountTable.isMountPoint(canonMapper) {
                SyncManager.shared.flushBarrier(mountPoint: session.mapperMountPoint)
                var unmountOK = false
                if let graceful = try? CommandRunner.run("/usr/sbin/diskutil", arguments: ["unmount", session.mapperMountPoint], timeout: 20.0),
                   graceful.isSuccess || !MountTable.isMountPoint(canonMapper) {
                    unmountOK = true
                }
                if !unmountOK {
                    let forced = try? CommandRunner.run("/usr/sbin/diskutil", arguments: ["unmount", "force", session.mapperMountPoint], timeout: 20.0)
                    if forced?.isSuccess == true || !MountTable.isMountPoint(canonMapper) {
                        unmountOK = true
                    }
                }
                if !unmountOK {
                    let umountRes = try? CommandRunner.run("/sbin/umount", arguments: ["-f", session.mapperMountPoint], timeout: 20.0)
                    if umountRes?.isSuccess == true || !MountTable.isMountPoint(canonMapper) {
                        unmountOK = true
                    }
                }
                if !unmountOK && MountTable.isMountPoint(canonMapper) {
                    throw MontserratError.unmountFailed(
                        session.mapperMountPoint,
                        details: "Failed to unmount \(session.containerKind) container '\(session.volumeName)'."
                    )
                }
            }

            // 3. Also verify inner mount point is actually gone before terminating mapper
            if let canonInner, canonInner != canonMapper, MountTable.isMountPoint(canonInner) {
                throw MontserratError.unmountFailed(
                    canonInner,
                    details: "Inner volume '\(canonInner)' is still mounted; close open files or retry with administrator privileges."
                )
            }

            // 4. Terminate verified mapper/mount engine cleanly
            if session.pid > 1 {
                let isVerified = {
                    MountManager.isVerifiedEngineProcess(
                        pid: session.pid,
                        expectedEnginePath: "montserrat-mapper",
                        expectedEngineName: "montserrat-mapper"
                    ) ||
                    MountManager.isVerifiedEngineProcess(
                        pid: session.pid,
                        expectedEnginePath: "apple-explorer-mount",
                        expectedEngineName: "apple-explorer-mount"
                    )
                }
                if isVerified() {
                    kill(session.pid, SIGTERM)
                    let deadline = Date().addingTimeInterval(1.5)
                    while Date() < deadline {
                        if kill(session.pid, 0) != 0 { break }
                        usleep(50_000)
                    }
                    if kill(session.pid, 0) == 0 && isVerified() {
                        kill(session.pid, SIGKILL)
                    }
                }
            }

            // 5. Never remove a live mount point or non-empty directory
            if !MountTable.isMountPoint(canonMapper) {
                let contents = (try? FileManager.default.contentsOfDirectory(atPath: session.mapperMountPoint)) ?? []
                if contents.isEmpty {
                    try? FileManager.default.removeItem(atPath: session.mapperMountPoint)
                }
            }
            removeSession(id: session.id)
        }
    }

    private func writeSessions(_ list: [UnlockedContainerSession]) {
        try? JSONEncoder().encode(list).write(to: sessionsFileURL, options: .atomic)
        #if canImport(Darwin)
        if PrivilegeManager.isRoot {
            Darwin.chmod(sessionsFileURL.path, 0o644)
        }
        #endif
    }

    private func saveSession(_ session: UnlockedContainerSession) {
        lock.lock()
        defer { lock.unlock() }
        var list = decodeSessions(at: sessionsFileURL)
        list.removeAll { $0.id == session.id }
        list.append(session)
        writeSessions(list)
    }

    private func removeSession(id: String) {
        lock.lock()
        defer { lock.unlock() }
        var list = decodeSessions(at: sessionsFileURL)
        guard !list.isEmpty else { return }
        list.removeAll { $0.id == id }
        writeSessions(list)
    }
}
