import Foundation
import CCowFS
#if canImport(Darwin)
import Darwin
#endif

public struct RepairResult: Sendable {
    public let success: Bool
    public let exitCode: Int32
    public let wasClean: Bool
    public let errorsCorrected: Bool
    public let errorsUncorrected: Bool
    public let details: String

    public init(
        success: Bool,
        exitCode: Int32,
        wasClean: Bool,
        errorsCorrected: Bool,
        errorsUncorrected: Bool,
        details: String
    ) {
        self.success = success
        self.exitCode = exitCode
        self.wasClean = wasClean
        self.errorsCorrected = errorsCorrected
        self.errorsUncorrected = errorsUncorrected
        self.details = details
    }
}

public enum DiskRepairTool {
    private static func combinedOutput(stdout: String, stderr: String) -> String {
        let parts = [stdout, stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.joined(separator: "\n")
    }

    /// Runs filesystem check or repair (e2fsck for ext2/3/4, ntfsfix for ntfs).
    /// When autoFix is false, operates strictly in read-only inspection mode (-n).
    public static func repair(target: String, force: Bool = false, autoFix: Bool = true, superblockBlock: UInt64? = nil) throws -> RepairResult {
        let rawNormalized = DiskProbe.normalizeTargetPath(target)
        let normalizedTarget = rawNormalized.hasPrefix("/")
            ? rawNormalized
            : URL(fileURLWithPath: rawNormalized).path
        if MountManager.shared.isTargetMounted(normalizedTarget) {
            throw MontserratError.mountFailed(normalizedTarget, details: "Volume is currently mounted. Unmount \(normalizedTarget) before checking or repairing.")
        }

        let isBlockDevice = DiskProbe.isDevicePath(normalizedTarget)
        if isBlockDevice {
            let validated = try SafetyPolicy.validateBlockDevice(target: normalizedTarget)
            if let vol = validated.volume, vol.isMounted {
                throw MontserratError.mountFailed(normalizedTarget, details: "Volume is currently mounted. Unmount \(normalizedTarget) before checking or repairing.")
            }
        }

        let probe = SuperblockProbe.probe(path: normalizedTarget)
        let kind = probe?.fileSystem ?? .unknown
        let resolvedSb = superblockBlock ?? probe?.backupSuperblockBlock

        switch kind {
        case .ext2, .ext3, .ext4:
            return try repairExt(target: normalizedTarget, force: force, autoFix: autoFix, superblockBlock: resolvedSb)
        case .ntfs:
            return try repairNtfs(target: normalizedTarget, autoFix: autoFix)
        case .xfs:
            return try repairCowFS(target: normalizedTarget, kind: COWFS_KIND_XFS, binaryName: "xfsck", force: force, autoFix: autoFix)
        case .btrfs:
            return try repairCowFS(target: normalizedTarget, kind: COWFS_KIND_BTRFS, binaryName: "btrfsck", force: force, autoFix: autoFix)
        default:
            throw MontserratError.unsupportedFileSystem("Check and repair is not supported for \(kind.displayName).")
        }
    }

    private static func repairExt(target: String, force: Bool, autoFix: Bool, superblockBlock: UInt64?) throws -> RepairResult {
        guard let e2fsck = EngineRegistry.findBinary("e2fsck") else {
            throw MontserratError.engineNotFound("e2fsck")
        }

        var args: [String] = []
        if let sb = superblockBlock {
            args.append("-b")
            args.append("\(sb)")
        }
        if autoFix {
            args.append("-p") // Preen (automatic safe repair)
        } else {
            args.append("-n") // Non-interactive read-only check
        }
        if force {
            args.append("-f") // Force checking even if marked clean
        }
        args.append(target)

        let result = try CommandRunner.run(e2fsck, arguments: args)
        let code = result.exitCode

        let wasClean = (code == 0)
        let errorsCorrected = autoFix && ((code & 1) != 0 || (code & 2) != 0)
        let errorsUncorrected = (code & 4) != 0

        let output = combinedOutput(stdout: result.stdout, stderr: result.stderr)

        return RepairResult(
            success: code == 0 || (autoFix && (code == 1 || code == 2)),
            exitCode: code,
            wasClean: wasClean,
            errorsCorrected: errorsCorrected,
            errorsUncorrected: errorsUncorrected,
            details: output
        )
    }

    private static func repairNtfs(target: String, autoFix: Bool) throws -> RepairResult {
        guard let ntfsfix = EngineRegistry.findBinary("ntfsfix") else {
            throw MontserratError.engineNotFound("ntfsfix")
        }

        // Use -n (no-action / read-only check) when autoFix is false; use -d only when explicitly repairing
        let flag = autoFix ? "-d" : "-n"
        let result = try CommandRunner.run(ntfsfix, arguments: [flag, target])
        let code = result.exitCode
        let output = combinedOutput(stdout: result.stdout, stderr: result.stderr)

        return RepairResult(
            success: code == 0,
            exitCode: code,
            wasClean: code == 0,
            errorsCorrected: autoFix && (code == 0),
            errorsUncorrected: code != 0,
            details: output
        )
    }

    private static func repairCowFS(
        target: String,
        kind: cowfs_kind_t,
        binaryName: String,
        force: Bool,
        autoFix: Bool
    ) throws -> RepairResult {
        if let bin = EngineRegistry.findBinary(binaryName) {
            var args: [String] = [autoFix ? "-p" : "-n"]
            if force { args.append("-f") }
            args.append(target)
            let result = try CommandRunner.run(bin, arguments: args)
            let code = result.exitCode
            let output = combinedOutput(stdout: result.stdout, stderr: result.stderr)
            return RepairResult(
                success: code == 0 || (autoFix && code == 1),
                exitCode: code,
                wasClean: code == 0,
                errorsCorrected: autoFix && code == 1,
                errorsUncorrected: code >= 4 || code < 0,
                details: output
            )
        }

        var reportBuf = [CChar](repeating: 0, count: 1024)
        let rc = target.withCString { cTarget in
            cowfs_fsck(kind, cTarget, autoFix ? 1 : 0, &reportBuf, reportBuf.count)
        }
        let report = reportBuf.withUnsafeBufferPointer { ptr in
            String(cString: ptr.baseAddress!)
        }
        let code: Int32 = rc < 0 ? 4 : rc
        return RepairResult(
            success: code == 0 || (autoFix && code == 1),
            exitCode: code,
            wasClean: code == 0,
            errorsCorrected: autoFix && code == 1,
            errorsUncorrected: code >= 4,
            details: report.isEmpty ? (rc < 0 ? String(cString: strerror(-rc)) : "Filesystem check completed") : report
        )
    }
}
