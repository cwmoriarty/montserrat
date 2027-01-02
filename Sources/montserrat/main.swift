import Foundation
import MontserratCore
#if canImport(Darwin)
import Darwin
#endif

struct MontserratCLI {
    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        guard !args.isEmpty else {
            printUsage()
            exit(0)
        }

        let command = args[0]
        let subArgs = Array(args.dropFirst())

        do {
            switch command {
            case "list":
                try handleList(args: subArgs)
            case "probe":
                try handleProbe(args: subArgs)
            case "mount":
                try handleMount(args: subArgs)
            case "unmount", "umount":
                try handleUnmount(args: subArgs)
            case "eject":
                try handleEject(args: subArgs)
            case "status":
                try handleStatus(args: subArgs)
            case "check", "fsck":
                try handleCheck(args: subArgs)
            case "repair":
                try handleRepair(args: subArgs)
            case "format", "mkfs":
                try handleFormat(args: subArgs)
            case "luks":
                try handleLUKS(args: subArgs)
            case "lvm":
                try handleLVM(args: subArgs)
            case "raid":
                try handleRAID(args: subArgs)
            case "sparsebundle", "timemachine", "backup":
                try handleBackupBundle(args: subArgs)
            case "recover":
                try handleRecover(args: subArgs)
            case "cleanup-daemon":
                try handleCleanupLegacyDaemon()
            case "doctor":
                try handleDoctor(args: subArgs)
            case "completions":
                handleCompletions(args: subArgs)
            case "engines":
                handleEngines()
            case "install-fuse-t":
                try handleInstallFuseT()
            case "-h", "--help", "help":
                printUsage()
            case "-v", "--version", "version":
                print("montserrat version \(MontserratVersion.runtimeVersion) (macOS 13+)")
            default:
                print("Unknown command: \(command)\n")
                printUsage()
                exit(1)
            }
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }

    static func printUsage() {
        print("""
        montserrat - Native Linux and NTFS filesystem tool for macOS 13+

        Usage: montserrat <command> [options]

        Commands:
          list [--all] [--json]            List external disks and partitions (--all: include internal)
          probe <disk|file> [--json]       Inspect superblock across 40+ filesystems and containers
          mount <disk|file> [options]      Mount ext2/3/4 or NTFS RW, or XFS/Btrfs/ZFS/HFS+/archival RO
          unmount <disk|mountpoint|--all>  Unmount cleanly and flush cache buffers (--all: unmount all)
          eject <disk|--all>               Unmount all partitions and eject disk safely (--all: all external)
          status [--json]                  Show volumes currently mounted by Montserrat
          check <disk|file> [--force]      Read-only filesystem consistency check (ext2/3/4, NTFS)
          repair <disk|file> [--force]     Repair filesystem errors (ext2/3/4, NTFS)
          format <disk|file> [options]     Format partition (ext4, ext3, ext2, ntfs)
          luks <info|unlock|lock|status>   Inspect and unlock LUKS1/LUKS2 (PBKDF2 and Argon2id) volumes
          lvm <scan|activate|deactivate>   Inspect and assemble single- or multi-disk LVM2 volume groups
          raid <scan|assemble|stop>        Inspect and assemble Linux mdadm RAID-0/1/5 arrays
          sparsebundle <info|mount|extract|unmount> Mount or extract .sparsebundle, Backups.backupdb, or APFS snapshots
          recover <disk|file> [options]    Generate diagnostics and launch TestDisk-NG / PhotoRec-NG
          cleanup-daemon                   Remove any legacy v1.x montserratd LaunchDaemon
          doctor [--json]                  Check system readiness, FSKit, FUSE-T, and engines
          completions <zsh|bash|fish>      Print shell completion script
          engines                          Check status and paths of filesystem engines
          install-fuse-t                   Install bundled FUSE-T runtime package

        Mount Options:
          --read-only, --ro, -r            Mount in read-only mode
          --at <path>                      Custom mount point directory
          --backend <auto|fskit|fuse-t>    Mount runtime preference on macOS 15.4+ (default: auto)
          --auto-repair                    Run automatic repair before mounting if volume is unclean
          --allow-unclean                  Mount even if journal replay or fsck is needed
          --allow-other                    Allow other local macOS user accounts to access the mount
          --fakeroot                       Enable ext4 fakeroot ownership mapping
          --extra-dev <disk|file>          Additional member device for multi-device OpenZFS or Btrfs pools (repeatable)
          --timeout <seconds>              Mount timeout in seconds (default: 30)

        Format Options:
          --type <ext4|ext3|ext2|ntfs>     Filesystem type (default: ext4)
          --label <Name>                   Volume label (default: Montserrat)
          --block-size <1024|2048|4096>    Block size in bytes (default: 4096)
          --flash                          Align ext4 stride (4MB) for SD cards and USB flash media
          --force                          Pass force flag to underlying mkfs utility
          --yes, -y                        Confirm destructive format without interactive prompt

        Examples:
          montserrat list
          montserrat probe /dev/disk4s1
          montserrat mount /dev/disk4s1
          montserrat check /dev/disk4s1
          montserrat repair /dev/disk4s1
          montserrat format /dev/disk4s1 --type ext4 --label "LinuxBackup" --yes
          montserrat engines
        """)
    }

    // MARK: - Argument Parsing Helpers
    static func extractPositionals(from args: [String], valueFlags: Set<String> = []) -> [String] {
        var result: [String] = []
        var idx = 0
        while idx < args.count {
            let tok = args[idx]
            if tok == "--" {
                if idx + 1 < args.count {
                    result.append(contentsOf: args[(idx + 1)...])
                }
                break
            } else if valueFlags.contains(tok) {
                idx += 2
                continue
            } else if tok.hasPrefix("--"), tok.contains("=") {
                idx += 1
                continue
            } else if !tok.hasPrefix("-") {
                result.append(tok)
            }
            idx += 1
        }
        return result
    }

    static func optionValue(for flag: String, in args: [String]) -> String? {
        let eqPrefix = "\(flag)="
        for idx in args.indices {
            if args[idx] == flag, idx + 1 < args.count {
                return args[idx + 1]
            } else if args[idx].hasPrefix(eqPrefix) {
                return String(args[idx].dropFirst(eqPrefix.count))
            }
        }
        return nil
    }

    static func optionValues(for flag: String, in args: [String]) -> [String] {
        let eqPrefix = "\(flag)="
        var values: [String] = []
        var idx = 0
        while idx < args.count {
            if args[idx] == flag, idx + 1 < args.count {
                values.append(args[idx + 1])
                idx += 2
                continue
            } else if args[idx].hasPrefix(eqPrefix) {
                values.append(String(args[idx].dropFirst(eqPrefix.count)))
            }
            idx += 1
        }
        return values
    }

    // MARK: - Handlers
    static func handleList(args: [String]) throws {
        let includeAll = args.contains("--all")
        let asJson = args.contains("--json")

        let disks = DiskProbe.listDisks(includeInternal: includeAll)

        if asJson {
            let data = try JSONEncoder().encode(disks)
            if let str = String(data: data, encoding: .utf8) {
                print(str)
            }
            return
        }

        if disks.isEmpty {
            print("No external disks found.")
            return
        }

        let byteFormatter = ByteCountFormatter()
        byteFormatter.countStyle = .file

        for disk in disks {
            let diskSizeStr = byteFormatter.string(fromByteCount: Int64(min(disk.size, UInt64(Int64.max))))
            let conn = disk.connection ?? "Unknown"
            print("Disk /dev/\(disk.bsdName) [\(disk.name), \(diskSizeStr), \(conn)]:")

            if disk.volumes.isEmpty {
                print("  (no partitions)")
                continue
            }

            for vol in disk.volumes {
                let partSizeStr = byteFormatter.string(fromByteCount: Int64(min(vol.size, UInt64(Int64.max))))
                let fs = vol.fileSystem.kind.displayName
                let label = vol.fileSystem.label ?? "Untitled"
                let state = vol.fileSystem.state == .clean ? "" : " [\(vol.fileSystem.state.description)]"
                let mount: String
                if let effective = vol.effectiveMountPoint {
                    mount = " -> \(effective)"
                } else {
                    mount = ""
                }

                print("  - /dev/\(vol.bsdName): \(fs) \"\(label)\" (\(partSizeStr))\(state)\(mount)")
            }
        }
    }

    static func handleProbe(args: [String]) throws {
        guard let rawTarget = extractPositionals(from: args).first else {
            print("Usage: montserrat probe <disk|file> [--json]")
            exit(1)
        }
        let target = DiskProbe.normalizeTargetPath(rawTarget)
        let asJson = args.contains("--json")

        if let probe = SuperblockProbe.probe(path: target) {
            if asJson {
                var dict: [String: Any] = [
                    "target": target,
                    "fileSystem": probe.fileSystem.rawValue,
                    "displayName": probe.fileSystem.displayName,
                    "state": probe.state.rawValue,
                    "supported": probe.fileSystem.isSupportedByMontserrat,
                    "readOnlySupported": probe.fileSystem.isReadOnlySupported,
                    "container": probe.fileSystem.isContainer,
                    "detectionOnly": probe.fileSystem.isDetectionOnly
                ]
                if let label = probe.label { dict["label"] = label }
                if let uuid = probe.uuid { dict["uuid"] = uuid }
                let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
                print(String(data: data, encoding: .utf8) ?? "")
            } else {
                print("Probe results for \(target):")
                print("  File System: \(probe.fileSystem.displayName)")
                print("  State:       \(probe.state.description)")
                if let label = probe.label {
                    print("  Label:       \(label)")
                }
                if let uuid = probe.uuid {
                    print("  UUID:        \(uuid)")
                }
                if probe.fileSystem.isSupportedByMontserrat {
                    print("  Supported:   Yes (read-write)")
                } else if probe.fileSystem.isReadOnlySupported {
                    print("  Supported:   Yes (read-only)")
                } else if probe.fileSystem.isGuidedContainer {
                    let hint: String
                    if probe.fileSystem == .lvm2 {
                        hint = "montserrat lvm scan \(target)"
                    } else if probe.fileSystem == .linuxRaid {
                        hint = "montserrat raid scan \(target)"
                    } else {
                        hint = "montserrat luks info \(target)"
                    }
                    print("  Supported:   Guided container (run '\(hint)')")
                } else if probe.fileSystem.isContainer {
                    print("  Supported:   No (storage container — inspect with TestDisk-NG: https://github.com/cwmoriarty/TestDisk-NG)")
                } else if probe.fileSystem.isDetectionOnly {
                    print("  Supported:   No (superblock detection only)")
                } else {
                    print("  Supported:   No")
                }
            }
        } else {
            print("No recognized superblock found on \(target).")
            exit(1)
        }
    }

    static func handleMount(args: [String]) throws {
        guard let rawTarget = extractPositionals(from: args, valueFlags: ["--at", "--timeout", "--backend", "--extra-dev"]).first else {
            print("Usage: montserrat mount <disk|file|dev1,dev2,...> [--extra-dev <disk|file>] [--read-only] [--at <path>] [--auto-repair] [--allow-unclean] [--allow-other] [--fakeroot]")
            exit(1)
        }
        let extraDevs = optionValues(for: "--extra-dev", in: args)
        let resolvedDevices = MountManager.resolveTargetDevices(target: rawTarget, extraDevices: extraDevs)
        let target = resolvedDevices.first ?? DiskProbe.normalizeTargetPath(rawTarget)
        let extraDevices = Array(resolvedDevices.dropFirst())

        let readOnly = args.contains("--read-only") || args.contains("--ro") || args.contains("-r")
        let allowUnclean = args.contains("--allow-unclean")
        let autoRepair = args.contains("--auto-repair")
        let allowOther = args.contains("--allow-other")
        let fakeroot = args.contains("--fakeroot")

        var customMountURL: URL? = nil
        if let atVal = optionValue(for: "--at", in: args) {
            customMountURL = URL(fileURLWithPath: atVal)
        }

        var timeout: Double = 30.0
        if let tVal = optionValue(for: "--timeout", in: args),
           let parsedTimeout = Double(tVal), parsedTimeout > 0 {
            timeout = parsedTimeout
        }

        var backend: MountBackendPreference = .auto
        if let bVal = optionValue(for: "--backend", in: args),
           let parsed = MountBackendPreference(rawValue: bVal.lowercased()) {
            backend = parsed
        }

        let req = MountRequest(
            target: target,
            extraDevices: extraDevices,
            readOnly: readOnly,
            mountPoint: customMountURL,
            backend: backend,
            allowUnclean: allowUnclean,
            autoRepair: autoRepair,
            allowOther: allowOther,
            fakeroot: fakeroot,
            timeout: timeout
        )

        let displayTarget = resolvedDevices.joined(separator: ",")
        print("Mounting \(displayTarget)...")
        let record = try MountManager.shared.mount(req)
        print("Successfully mounted at: \(record.mountPoint)")
        print("  Engine:      \(record.engine)")
        print("  Mode:        \(record.readOnly ? "Read-Only" : "Read-Write")")
        if record.fileSystem.isReadOnlySupported {
            print("  Notice:      \(record.fileSystem.displayName) is mounted in read-only mode.")
        } else if !readOnly && record.readOnly {
            print("  Notice:      Volume was mounted read-only because the filesystem requires check/repair.")
            print("               Run 'montserrat repair \(target)' to repair, or pass '--auto-repair'.")
        }
    }

    static func handleUnmount(args: [String]) throws {
        let force = args.contains("--force") || args.contains("-f")
        if args.contains("--all") || args.contains("-a") {
            let mounts = MountManager.shared.activeMounts()
            let sessions = ContainerManager.shared.activeSessions()
            if mounts.isEmpty && sessions.isEmpty {
                print("No active Montserrat mounts or container sessions.")
                return
            }
            var failures: [String] = []
            for session in sessions {
                do {
                    try ContainerManager.shared.closeContainer(targetOrID: session.id)
                    print("Closed \(session.containerKind) session \(session.volumeName).")
                } catch {
                    failures.append("\(session.volumeName): \(error.localizedDescription)")
                }
            }
            for rec in MountManager.shared.activeMounts() {
                do {
                    try MountManager.shared.unmount(target: rec.mountPoint, force: force)
                    print("Unmounted \(rec.mountPoint).")
                } catch {
                    failures.append("\(rec.mountPoint): \(error.localizedDescription)")
                }
            }
            if !failures.isEmpty {
                throw MontserratError.unmountFailed("--all", details: failures.joined(separator: "; "))
            }
            return
        }

        guard let rawTarget = extractPositionals(from: args).first else {
            print("Usage: montserrat unmount <disk|mountpoint|--all> [--force]")
            exit(1)
        }
        let target = DiskProbe.normalizeTargetPath(rawTarget)

        print("Unmounting \(target)...")
        try MountManager.shared.unmount(target: target, force: force)
        print("Successfully unmounted \(target). Cache flushed to disk.")
    }

    static func handleEject(args: [String]) throws {
        if args.contains("--all") || args.contains("-a") {
            let externalDisks = DiskProbe.listDisks(includeInternal: false).filter { !$0.isProtected }
            if externalDisks.isEmpty {
                print("No external disks to eject.")
                return
            }
            var failures: [String] = []
            for disk in externalDisks {
                do {
                    try MountManager.shared.eject(target: disk.bsdName)
                    print("Ejected /dev/\(disk.bsdName) (\(disk.name)).")
                } catch {
                    failures.append("/dev/\(disk.bsdName): \(error.localizedDescription)")
                }
            }
            if !failures.isEmpty {
                throw MontserratError.commandFailed("eject --all", exitCode: 1, output: failures.joined(separator: "; "))
            }
            return
        }

        guard let rawTarget = extractPositionals(from: args).first else {
            print("Usage: montserrat eject <disk|--all>")
            exit(1)
        }
        let target = DiskProbe.normalizeTargetPath(rawTarget)

        print("Ejecting \(target)...")
        try MountManager.shared.eject(target: target)
        print("Disk \(target) successfully unmounted and ejected. Safe to unplug.")
    }

    static func handleStatus(args: [String]) throws {
        let asJson = args.contains("--json")
        let mounts = MountManager.shared.activeMounts()

        if asJson {
            let data = try JSONEncoder().encode(mounts)
            print(String(data: data, encoding: .utf8) ?? "[]")
            return
        }

        if mounts.isEmpty {
            print("No volumes currently mounted by Montserrat.")
            return
        }

        print("Active Montserrat Mounts:")
        for m in mounts {
            let mode = m.readOnly ? "RO" : "RW"
            print("  - \(m.source) mounted on \(m.mountPoint) (\(m.fileSystem.displayName), \(mode), pid: \(m.pid))")
        }
    }

    static func handleCheck(args: [String]) throws {
        guard let rawTarget = extractPositionals(from: args).first else {
            print("Usage: montserrat check <disk|file> [--force]")
            exit(1)
        }
        let target = DiskProbe.normalizeTargetPath(rawTarget)
        let force = args.contains("--force")

        print("Checking filesystem on \(target) (read-only mode)...")
        let res = try DiskRepairTool.repair(target: target, force: force, autoFix: false)
        if res.wasClean {
            print("Filesystem is clean.")
        } else {
            print("Filesystem has errors or requires attention (Exit code: \(res.exitCode)).")
            print(res.details)
            exit(res.exitCode != 0 ? res.exitCode : 1)
        }
    }

    static func handleRepair(args: [String]) throws {
        guard let rawTarget = extractPositionals(from: args).first else {
            print("Usage: montserrat repair <disk|file> [--force]")
            exit(1)
        }
        let target = DiskProbe.normalizeTargetPath(rawTarget)
        let force = args.contains("--force")

        print("Repairing filesystem on \(target)...")
        let res = try DiskRepairTool.repair(target: target, force: force, autoFix: true)
        if res.success {
            if res.errorsCorrected {
                print("Errors were successfully corrected.")
            } else if res.wasClean {
                print("Filesystem was already clean. No repairs needed.")
            }
        } else {
            print("Repair completed with warnings or uncorrected errors (Exit code: \(res.exitCode)).")
            print(res.details)
            exit(res.exitCode != 0 ? res.exitCode : 1)
        }
    }

    static func handleFormat(args: [String]) throws {
        guard let rawTarget = extractPositionals(from: args, valueFlags: ["--type", "--label", "--block-size"]).first else {
            print("Usage: montserrat format <disk|file> [--type ext4|ext3|ext2|ntfs] [--label <Name>] [--block-size <size>] [--flash] [--force] [--yes]")
            exit(1)
        }
        let target = DiskProbe.normalizeTargetPath(rawTarget)

        var type: FileSystemKind = .ext4
        if let tVal = optionValue(for: "--type", in: args) {
            let tStr = tVal.lowercased()
            if tStr == "ext2" { type = .ext2 }
            else if tStr == "ext3" { type = .ext3 }
            else if tStr == "ntfs" { type = .ntfs }
            else if tStr == "ext4" { type = .ext4 }
            else {
                throw MontserratError.unsupportedFileSystem("Formatting as '\(tStr)' is not supported (supported: ext4, ext3, ext2, ntfs).")
            }
        }

        var label = "Montserrat"
        if let lVal = optionValue(for: "--label", in: args) {
            label = lVal
        }

        var blockSize: Int? = 4096
        if let bVal = optionValue(for: "--block-size", in: args),
           let parsedBs = Int(bVal) {
            blockSize = parsedBs
        }

        let force = args.contains("--force")
        let confirmed = args.contains("--yes") || args.contains("-y") || force
        let isFlash = args.contains("--flash") || args.contains("--sd-card")

        // Fail-closed safety validation before prompting so internal disks are rejected immediately
        let isBlockDevice = DiskProbe.isDevicePath(target)
        if isBlockDevice {
            let validated = try SafetyPolicy.validateBlockDevice(target: target)
            if let vol = validated.volume, vol.isMounted {
                throw MontserratError.mountFailed(target, details: "Volume is currently mounted. Unmount \(target) before formatting.")
            }
        }

        if !confirmed {
            if isatty(STDIN_FILENO) != 0 {
                print("WARNING: All data on \(target) will be permanently erased.")
                print("Type 'YES' to confirm formatting \(target) as \(type.displayName): ", terminator: "")
                fflush(stdout)
                let answer = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if answer != "YES" {
                    print("Format cancelled.")
                    exit(1)
                }
            } else {
                fputs("Error: Formatting \(target) requires interactive confirmation or the --yes flag.\n", stderr)
                exit(1)
            }
        }

        print("Formatting \(target) as \(type.displayName) [Label: \"\(label)\"]...")
        let opts = FormatOptions(type: type, label: label, blockSize: blockSize, force: force || confirmed, isFlashOptimized: isFlash)
        let res = try DiskFormatTool.format(target: target, options: opts)
        if res.isSuccess {
            print("Successfully formatted \(target).")
        }
    }

    static func handleCleanupLegacyDaemon() throws {
        guard PrivilegeManager.hasLegacyDaemonInstalled() else {
            print("No legacy montserratd LaunchDaemon is installed.")
            return
        }
        try PrivilegeManager.removeLegacyDaemon()
        print("Removed legacy com.cwmoriarty.montserratd LaunchDaemon and staged support files.")
    }

    static func handleLUKS(args: [String]) throws {
        let sub = args.first ?? "status"
        let rest = Array(args.dropFirst())
        let asJson = rest.contains("--json")

        switch sub {
        case "info":
            guard let target = rest.first(where: { !$0.hasPrefix("-") }) else {
                print("Usage: montserrat luks info <disk|file> [--json]")
                exit(1)
            }
            let info = try ContainerManager.shared.inspectLUKS(target: target)
            if asJson {
                let data = try JSONEncoder().encode(info)
                print(String(data: data, encoding: .utf8) ?? "{}")
            } else {
                print("LUKS\(info.version) Container (\(target)):")
                print("  Cipher:         \(info.cipher)-\(info.cipherMode) (\(info.keyBytes * 8)-bit)")
                print("  Hash Spec:      \(info.hashSpec)")
                print("  Sector Size:    \(info.sectorSize) bytes")
                print("  Payload Offset: \(info.payloadOffset) bytes")
                print("  Active Slots:   \(info.activeSlots)")
                print("  UUID:           \(info.uuid)")
                if let label = info.label {
                    print("  Label:          \(label)")
                }
            }
        case "unlock":
            guard let target = rest.first(where: { !$0.hasPrefix("-") }) else {
                print("Usage: montserrat luks unlock <disk|file> [--passphrase-stdin] [--read-write] [--no-mount]")
                exit(1)
            }
            let readOnly = !(rest.contains("--read-write") || rest.contains("--rw"))
            let mountInner = !rest.contains("--no-mount")
            let passStdin = rest.contains("--passphrase-stdin") || isatty(STDIN_FILENO) == 0

            let passphrase: String
            if passStdin {
                passphrase = readLine()?.trimmingCharacters(in: .newlines) ?? ""
            } else if let cPass = getpass("Enter LUKS passphrase for \(target): ") {
                passphrase = String(cString: cPass)
            } else {
                passphrase = ""
            }

            let session = try ContainerManager.shared.unlockLUKS(
                target: target,
                passphrase: passphrase,
                readOnly: readOnly,
                mountInnerVolume: mountInner
            )
            print("Unlocked \(session.containerKind) container (\(session.id)):")
            print("  Virtual Block:  \(session.virtualBlockPath)")
            if let inner = session.innerFileSystem {
                print("  Inner FS:       \(inner)")
            }
            if let mnt = session.mountedVolumePoint {
                print("  Mounted At:     \(mnt)")
            } else if let err = session.innerMountError {
                print("  Mount Warning:  Unlocked, but inner volume mount failed: \(err)")
            }
        case "lock", "close":
            guard let target = rest.first(where: { !$0.hasPrefix("-") }) else {
                print("Usage: montserrat luks lock <disk|session-id>")
                exit(1)
            }
            try ContainerManager.shared.closeContainer(targetOrID: target)
            print("Locked container \(target).")
        case "status":
            let sessions = ContainerManager.shared.activeSessions()
            if asJson {
                let data = try JSONEncoder().encode(sessions)
                print(String(data: data, encoding: .utf8) ?? "[]")
            } else if sessions.isEmpty {
                print("No unlocked LUKS or active LVM2 container sessions.")
            } else {
                print("Active Container Sessions:")
                for s in sessions {
                    let mnt = s.mountedVolumePoint.map { " -> \($0)" } ?? ""
                    print("  - \(s.id) [\(s.containerKind), \(s.innerFileSystem ?? "raw")]: \(s.virtualBlockPath)\(mnt)")
                }
            }
        default:
            print("Usage: montserrat luks <info|unlock|lock|status>")
            exit(1)
        }
    }

    static func handleLVM(args: [String]) throws {
        let sub = args.first ?? "scan"
        let rest = Array(args.dropFirst())
        let asJson = rest.contains("--json")

        switch sub {
        case "scan":
            guard let target = rest.first(where: { !$0.hasPrefix("-") }) else {
                print("Usage: montserrat lvm scan <disk|file> [--json]")
                exit(1)
            }
            let vg = try ContainerManager.shared.scanLVM2(target: target)
            if asJson {
                let data = try JSONEncoder().encode(vg)
                print(String(data: data, encoding: .utf8) ?? "{}")
            } else {
                print("LVM2 Volume Group '\(vg.vgName)' on \(target):")
                print("  PV UUID:      \(vg.pvUUID)")
                print("  Extent Size:  \(vg.extentBytes / 1024) KiB")
                if vg.logicalVolumes.isEmpty {
                    print("  Logical Volumes: (none)")
                } else {
                    print("  Logical Volumes:")
                    for lv in vg.logicalVolumes {
                        let mb = String(format: "%.1f MB", Double(lv.sizeBytes) / 1_048_576.0)
                        let fsDesc = lv.innerFileSystem ?? "unformatted/raw"
                        print("    - \(lv.name): \(mb) (\(fsDesc)) @ offset \(lv.pvByteOffset)")
                    }
                }
            }
        case "activate":
            var lvFilter: String? = nil
            var pvTargets: [String] = []
            var idx = 0
            while idx < rest.count {
                let tok = rest[idx]
                if tok == "--lv", idx + 1 < rest.count {
                    lvFilter = rest[idx + 1]
                    idx += 2
                    continue
                } else if !tok.hasPrefix("-") {
                    pvTargets.append(tok)
                }
                idx += 1
            }
            guard !pvTargets.isEmpty else {
                print("Usage: montserrat lvm activate <pv1> [pv2 ...] [--lv <name>] [--read-write] [--no-mount]")
                exit(1)
            }
            let readOnly = !(rest.contains("--read-write") || rest.contains("--rw"))
            let mountVols = !rest.contains("--no-mount")
            if pvTargets.count > 1 {
                let s = try ContainerManager.shared.activateMultiPVLVM2(
                    pvPaths: pvTargets,
                    lvName: lvFilter,
                    readOnly: readOnly,
                    mountVolumes: mountVols
                )
                let mnt = s.mountedVolumePoint.map { " -> mounted at \($0)" } ?? ""
                print("Activated multi-PV \(s.volumeName) at \(s.virtualBlockPath)\(mnt)")
                if let err = s.innerMountError {
                    print("  Mount Warning: \(err)")
                }
            } else {
                let sessions = try ContainerManager.shared.activateLVM2(
                    target: pvTargets[0],
                    lvName: lvFilter,
                    readOnly: readOnly,
                    mountVolumes: mountVols
                )
                for s in sessions {
                    let mnt = s.mountedVolumePoint.map { " -> mounted at \($0)" } ?? ""
                    print("Activated \(s.volumeName) at \(s.virtualBlockPath)\(mnt)")
                    if let err = s.innerMountError {
                        print("  Mount Warning: \(err)")
                    }
                }
            }
        case "deactivate":
            guard let target = rest.first(where: { !$0.hasPrefix("-") }) else {
                print("Usage: montserrat lvm deactivate <disk|session-id>")
                exit(1)
            }
            try ContainerManager.shared.closeContainer(targetOrID: target)
            print("Deactivated LVM2 session(s) for \(target).")
        default:
            print("Usage: montserrat lvm <scan|activate|deactivate>")
            exit(1)
        }
    }

    static func handleRAID(args: [String]) throws {
        let sub = args.first ?? "scan"
        let rest = Array(args.dropFirst())
        let asJson = rest.contains("--json")

        switch sub {
        case "scan", "info":
            guard let target = rest.first(where: { !$0.hasPrefix("-") }) else {
                print("Usage: montserrat raid scan <disk|file> [--json]")
                exit(1)
            }
            let info = try ContainerManager.shared.inspectRAIDMember(target: target)
            if asJson {
                let data = try JSONEncoder().encode(info)
                print(String(data: data, encoding: .utf8) ?? "{}")
            } else {
                print("Linux mdadm RAID Member on \(target):")
                print("  Metadata:     v\(info.majorVersion).\(info.minorVersion)")
                print("  Level:        RAID-\(info.level)")
                print("  Array Name:   \(info.setName)")
                print("  Array UUID:   \(info.setUUID)")
                print("  Member Role:  slot \(info.deviceRole) of \(info.raidDisks)")
                print("  Array Size:   \(info.arrayBytes) bytes")
            }
        case "assemble":
            var members = rest.filter { !$0.hasPrefix("-") }
            guard !members.isEmpty else {
                print("Usage: montserrat raid assemble <member1> [member2 ...] [--auto-siblings] [--no-mount]")
                exit(1)
            }
            if rest.contains("--auto-siblings"), let seedTarget = members.first,
               let seedInfo = try? ContainerManager.shared.inspectRAIDMember(target: seedTarget),
               !seedInfo.setUUID.isEmpty {
                var seen = Set(members.map { DiskProbe.normalizeTargetPath($0) })
                let externalDisks = DiskProbe.listDisks(includeInternal: false)
                for disk in externalDisks {
                    for vol in disk.volumes where vol.fileSystem.kind == .linuxRaid {
                        let cand = DiskProbe.normalizeTargetPath("/dev/\(vol.bsdName)")
                        if !seen.contains(cand),
                           let candInfo = try? ContainerManager.shared.inspectRAIDMember(target: cand),
                           candInfo.setUUID == seedInfo.setUUID {
                            members.append(cand)
                            seen.insert(cand)
                        }
                    }
                }
            }
            let mountVol = !rest.contains("--no-mount")
            let session = try ContainerManager.shared.assembleRAID(memberPaths: members, mountInnerVolume: mountVol)
            let mnt = session.mountedVolumePoint.map { " -> mounted at \($0)" } ?? ""
            print("Assembled \(session.containerKind) (\(session.volumeName)) at \(session.virtualBlockPath)\(mnt)")
            if let err = session.innerMountError {
                print("  Mount Warning: \(err)")
            }
        case "stop", "close":
            guard let target = rest.first(where: { !$0.hasPrefix("-") }) else {
                print("Usage: montserrat raid stop <session-id|mountpoint>")
                exit(1)
            }
            try ContainerManager.shared.closeContainer(targetOrID: target)
            print("Stopped RAID array session \(target).")
        default:
            print("Usage: montserrat raid <scan|assemble|stop>")
            exit(1)
        }
    }

    static func handleBackupBundle(args: [String]) throws {
        let sub = args.first ?? "info"
        let rest = Array(args.dropFirst())
        let asJson = rest.contains("--json")

        var snapshotName: String? = nil
        var password: String? = nil
        var volumeIdx: Int = -1
        var atURL: URL? = nil
        var pos: [String] = []
        var i = 0
        while i < rest.count {
            let a = rest[i]
            if a == "--snapshot", i + 1 < rest.count {
                snapshotName = rest[i + 1]; i += 2; continue
            } else if a == "--password", i + 1 < rest.count {
                password = rest[i + 1]; i += 2; continue
            } else if a == "--volume", i + 1 < rest.count {
                volumeIdx = Int(rest[i + 1]) ?? -1; i += 2; continue
            } else if a == "--at", i + 1 < rest.count {
                atURL = URL(fileURLWithPath: rest[i + 1]); i += 2; continue
            } else if a == "--passphrase-stdin" {
                password = readLine()?.trimmingCharacters(in: .newlines)
            } else if !a.hasPrefix("-") {
                pos.append(a)
            }
            i += 1
        }

        switch sub {
        case "info", "snapshots":
            guard let target = pos.first else {
                print("Usage: montserrat sparsebundle info <bundle|dmg|disk> [--password <pw>] [--json]")
                exit(1)
            }
            let info = try BackupBundleManager.shared.inspectBackup(target: target, password: password)
            if asJson {
                let data = try JSONEncoder().encode(info)
                print(String(data: data, encoding: .utf8) ?? "{}")
            } else {
                print("Backup / Bundle Inspection for \(target):")
                print("  Container:      \(info.containerKind)\(info.containerEncrypted ? " (encrypted)" : "")")
                print("  Virtual Size:   \(info.virtualSize) bytes")
                print("  File System:    \(info.primaryFileSystem) (\"\(info.label)\")")
                if info.hasBackupsDB {
                    print("  Time Machine:   Legacy HFS+ Backups.backupdb directory hard links detected")
                }
                if !info.snapshots.isEmpty {
                    print("  APFS Snapshots (\(info.snapshots.count)):")
                    for s in info.snapshots {
                        print("    - [xid=\(s.xid)] \(s.name)")
                    }
                }
            }
        case "mount":
            guard let target = pos.first else {
                print("Usage: montserrat sparsebundle mount <bundle|dmg|disk> [--snapshot <name>] [--volume <N>] [--at <path>]")
                exit(1)
            }
            let session = try BackupBundleManager.shared.mountBackup(
                target: target,
                mountPoint: atURL,
                volumeIndex: volumeIdx,
                snapshotName: snapshotName,
                password: password
            )
            print("Mounted \(session.volumeName) [\(session.containerKind)] -> \(session.mountedVolumePoint ?? session.mapperMountPoint)")
            if let err = session.innerMountError {
                print("  Mount Warning: \(err)")
            }
        case "extract":
            guard pos.count >= 2 else {
                print("Usage: montserrat sparsebundle extract <bundle|dmg|disk> [src_path] <dest_dir> [--snapshot <name>]")
                exit(1)
            }
            let srcPath = (pos.count >= 3) ? pos[1] : "/"
            let dstPath = (pos.count >= 3) ? pos[2] : pos[1]
            try BackupBundleManager.shared.extractBackupPath(
                target: pos[0],
                sourcePath: srcPath,
                destinationPath: dstPath,
                volumeIndex: volumeIdx,
                snapshotName: snapshotName,
                password: password
            )
            print("Extracted '\(srcPath)' from \(pos[0]) -> \(dstPath)")
        case "unmount", "umount":
            guard let target = pos.first else {
                print("Usage: montserrat sparsebundle unmount <mountpoint|session-id>")
                exit(1)
            }
            try ContainerManager.shared.closeContainer(targetOrID: target)
            print("Unmounted backup session \(target).")
        default:
            print("Usage: montserrat sparsebundle <info|mount|extract|unmount>")
            exit(1)
        }
    }

    static func handleRecover(args: [String]) throws {
        guard let rawTarget = extractPositionals(from: args).first else {
            print("Usage: montserrat recover <disk|file> [--photorec] [--print-command] [--json]")
            exit(1)
        }
        let target = DiskProbe.normalizeTargetPath(rawTarget)
        let preferPhotoRec = args.contains("--photorec")
        let printOnly = args.contains("--print-command") || isatty(STDIN_FILENO) == 0
        let asJson = args.contains("--json")

        let handoff = try RecoveryHandoff.prepareHandoff(target: target, preferPhotoRec: preferPhotoRec)
        if asJson {
            let data = try JSONEncoder().encode(handoff.report)
            print(String(data: data, encoding: .utf8) ?? "{}")
            return
        }

        print("Prepared recovery handoff report: \(handoff.reportFileURL.path)")
        for note in handoff.report.notes {
            print("  * \(note)")
        }

        if printOnly || handoff.executablePath == nil {
            print("Recovery command:")
            print("  \(handoff.shellCommand)")
            return
        }

        if let bin = handoff.executablePath {
            let cArgs: [UnsafeMutablePointer<CChar>?] = ([bin] + handoff.arguments).map { strdup($0) } + [nil]
            execv(bin, cArgs)
        }
    }

    static func handleDoctor(args: [String]) throws {
        let asJson = args.contains("--json")
        let report = SystemDoctor.run()
        if asJson {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(report)
            print(String(data: data, encoding: .utf8) ?? "{}")
        } else {
            print(report.formattedPlainText())
        }
        if report.hasErrors {
            exit(1)
        }
    }

    static func handleCompletions(args: [String]) {
        guard let shell = args.first?.lowercased() else {
            print("Usage: montserrat completions <zsh|bash|fish>")
            exit(1)
        }
        switch shell {
        case "zsh":
            print(#"""
            #compdef montserrat

            _montserrat() {
              local -a commands
              commands=(
                'list:List external disks and partitions'
                'probe:Inspect filesystem or container superblock'
                'mount:Mount a disk or image'
                'unmount:Unmount a volume or --all'
                'eject:Unmount and eject a disk or --all'
                'status:Show active Montserrat mounts'
                'check:Read-only filesystem check'
                'repair:Repair filesystem errors'
                'format:Format a partition or image'
                'luks:Inspect and unlock LUKS1/LUKS2 volumes'
                'lvm:Inspect and activate LVM2 volume groups'
                'raid:Inspect and assemble Linux mdadm RAID arrays'
                'sparsebundle:Inspect, mount, or extract macOS backup bundles'
                'recover:Generate diagnostics and launch TestDisk-NG / PhotoRec-NG'
                'cleanup-daemon:Remove legacy v1.x root daemon'
                'doctor:Check FSKit, FUSE-T, and engine readiness'
                'completions:Generate shell completion scripts'
                'engines:Show discovered engine binary paths'
                'install-fuse-t:Install FUSE-T runtime package'
              )

              if (( CURRENT == 2 )); then
                _describe -t commands 'montserrat command' commands
                return
              fi

              case "$words[2]" in
                mount)
                  _arguments \
                    '--read-only[Mount read-only]' \
                    '--ro[Mount read-only]' \
                    '--at[Custom mount point]:directory:_files -/' \
                    '--backend[Runtime backend]:backend:(auto fskit fuse-t)' \
                    '--auto-repair[Repair unclean filesystem before mount]' \
                    '--allow-unclean[Allow mounting unclean filesystem]' \
                    '--allow-other[Allow other local users]' \
                    '--fakeroot[Map ext4 ownership to current user]' \
                    '*--extra-dev[Extra pool member device]:file:_files' \
                    '--timeout[Mount timeout in seconds]:seconds:' \
                    '*:disk or image:_files'
                  ;;
                unmount|umount)
                  _arguments '--all[Unmount all active mounts]' '--force[Force unmount]' '*:target:_files'
                  ;;
                eject)
                  _arguments '--all[Eject all external disks]' '*:disk:_files'
                  ;;
                list)
                  _arguments '--all[Include internal disks]' '--json[Output JSON]'
                  ;;
                probe|status|doctor)
                  _arguments '--json[Output JSON]' '*:target:_files'
                  ;;
                check|fsck|repair)
                  _arguments '--force[Force check/repair]' '*:target:_files'
                  ;;
                format|mkfs)
                  _arguments \
                    '--type[Filesystem type]:type:(ext4 ext3 ext2 ntfs)' \
                    '--label[Volume label]:label:' \
                    '--block-size[Block size]:size:(1024 2048 4096)' \
                    '--flash[Optimize for SD/USB flash]' \
                    '--force[Force format]' \
                    '--yes[Skip confirmation]' \
                    '*:target:_files'
                  ;;
                luks)
                  _values 'luks subcommand' info unlock lock status
                  ;;
                lvm)
                  _values 'lvm subcommand' scan activate deactivate
                  ;;
                raid)
                  _values 'raid subcommand' scan assemble stop
                  ;;
                sparsebundle|timemachine|backup)
                  _values 'sparsebundle subcommand' info mount extract unmount
                  ;;
                completions)
                  _values 'shell' zsh bash fish
                  ;;
              esac
            }

            _montserrat "$@"
            """#)
        case "bash":
            print(#"""
            _montserrat_completions() {
              local cur prev words cword
              COMPREPLY=()
              cur="${COMP_WORDS[COMP_CWORD]}"
              prev="${COMP_WORDS[COMP_CWORD-1]}"

              local cmds="list probe mount unmount eject status check repair format luks lvm raid sparsebundle recover cleanup-daemon doctor completions engines install-fuse-t"
              if [[ ${COMP_CWORD} -eq 1 ]]; then
                COMPREPLY=( $(compgen -W "${cmds}" -- "${cur}") )
                return 0
              fi

              case "${COMP_WORDS[1]}" in
                mount)
                  COMPREPLY=( $(compgen -W "--read-only --at --backend --auto-repair --allow-unclean --allow-other --fakeroot --extra-dev --timeout" -f -- "${cur}") )
                  ;;
                unmount|umount)
                  COMPREPLY=( $(compgen -W "--all --force" -f -- "${cur}") )
                  ;;
                eject)
                  COMPREPLY=( $(compgen -W "--all" -f -- "${cur}") )
                  ;;
                list)
                  COMPREPLY=( $(compgen -W "--all --json" -- "${cur}") )
                  ;;
                format|mkfs)
                  COMPREPLY=( $(compgen -W "--type --label --block-size --flash --force --yes" -f -- "${cur}") )
                  ;;
                luks)
                  COMPREPLY=( $(compgen -W "info unlock lock status" -- "${cur}") )
                  ;;
                lvm)
                  COMPREPLY=( $(compgen -W "scan activate deactivate" -- "${cur}") )
                  ;;
                raid)
                  COMPREPLY=( $(compgen -W "scan assemble stop" -- "${cur}") )
                  ;;
                sparsebundle|timemachine|backup)
                  COMPREPLY=( $(compgen -W "info mount extract unmount" -- "${cur}") )
                  ;;
                completions)
                  COMPREPLY=( $(compgen -W "zsh bash fish" -- "${cur}") )
                  ;;
                *)
                  COMPREPLY=( $(compgen -f -- "${cur}") )
                  ;;
              esac
            }
            complete -F _montserrat_completions montserrat
            """#)
        case "fish":
            print(#"""
            complete -c montserrat -n "__fish_use_subcommand" -a list -d "List external disks and partitions"
            complete -c montserrat -n "__fish_use_subcommand" -a probe -d "Inspect filesystem or container superblock"
            complete -c montserrat -n "__fish_use_subcommand" -a mount -d "Mount a disk or image"
            complete -c montserrat -n "__fish_use_subcommand" -a unmount -d "Unmount a volume or --all"
            complete -c montserrat -n "__fish_use_subcommand" -a eject -d "Unmount and eject a disk or --all"
            complete -c montserrat -n "__fish_use_subcommand" -a status -d "Show active Montserrat mounts"
            complete -c montserrat -n "__fish_use_subcommand" -a check -d "Read-only filesystem check"
            complete -c montserrat -n "__fish_use_subcommand" -a repair -d "Repair filesystem errors"
            complete -c montserrat -n "__fish_use_subcommand" -a format -d "Format a partition or image"
            complete -c montserrat -n "__fish_use_subcommand" -a luks -d "Inspect and unlock LUKS volumes"
            complete -c montserrat -n "__fish_use_subcommand" -a lvm -d "Inspect and activate LVM2 volume groups"
            complete -c montserrat -n "__fish_use_subcommand" -a raid -d "Inspect and assemble mdadm RAID arrays"
            complete -c montserrat -n "__fish_use_subcommand" -a sparsebundle -d "Inspect, mount, or extract macOS backup bundles"
            complete -c montserrat -n "__fish_use_subcommand" -a recover -d "Generate diagnostics and launch recovery tools"
            complete -c montserrat -n "__fish_use_subcommand" -a cleanup-daemon -d "Remove legacy v1.x daemon"
            complete -c montserrat -n "__fish_use_subcommand" -a doctor -d "Check system readiness"
            complete -c montserrat -n "__fish_use_subcommand" -a completions -d "Print shell completion script"
            complete -c montserrat -n "__fish_use_subcommand" -a engines -d "Show engine paths"
            complete -c montserrat -n "__fish_use_subcommand" -a install-fuse-t -d "Install FUSE-T runtime"
            complete -c montserrat -n "__fish_seen_subcommand_from unmount umount" -l all -d "Unmount all active mounts"
            complete -c montserrat -n "__fish_seen_subcommand_from unmount umount" -l force -d "Force unmount"
            complete -c montserrat -n "__fish_seen_subcommand_from eject" -l all -d "Eject all external disks"
            complete -c montserrat -n "__fish_seen_subcommand_from completions" -a "zsh bash fish"
            """#)
        default:
            fputs("Error: Unsupported shell '\(shell)'. Choose one of: zsh, bash, fish.\n", stderr)
            exit(1)
        }
    }

    static func handleEngines() {
        let fskit = EngineRegistry.inspectFSKitExtensionStatus()
        print("Montserrat Engine and Dependency Status:")
        print("  Apple FSKit (15.4+): \(fskit.osSupported ? fskit.state.rawValue : "unavailable (< macOS 15.4)")")
        print("  FSKit Extension:     \(fskit.registeredPath ?? fskit.bundlePath ?? "Not staged")")
        print("  FUSE-T Installed:    \(EngineRegistry.isFuseTInstalled() ? "YES" : "NO")")

        let paths = EngineRegistry.discover()
        print("  fuse2fs (ext4):      \(paths.fuse2fs ?? "Not found")")
        print("  ntfs-3g (ntfs):      \(paths.ntfs3g ?? "Not found")")
        print("  ntfsfix (ntfs):      \(paths.ntfsfix ?? "Not found")")
        print("  montserrat-mapper:   \(paths.montserratMapper ?? "Not found")")
        print("  legacyfs:            \(paths.legacyfs ?? "Not found")")
        print("  legacyfs-mount:      \(paths.legacyfsMount ?? "Not found")")
        print("  apple-explorer:      \(paths.appleExplorer ?? "Not found")")
        print("  apple-explorer-mnt:  \(paths.appleExplorerMount ?? "Not found")")
        print("  mke2fs / e2fsck:     \(paths.mke2fs ?? "Not found") / \(paths.e2fsck ?? "Not found")")
        print("  mkntfs:              \(paths.mkntfs ?? "Not found")")
        let tdPath = EngineRegistry.findBinary("testdisk-ng", requireRootOwned: false)
        let prPath = EngineRegistry.findBinary("photorec-ng", requireRootOwned: false)
        print("  testdisk-ng:         \(tdPath ?? "Optional (https://github.com/cwmoriarty/TestDisk-NG)")")
        print("  photorec-ng:         \(prPath ?? "Optional (https://github.com/cwmoriarty/TestDisk-NG)")")
    }

    static func handleInstallFuseT() throws {
        var pkgCandidates = [
            "/usr/local/share/montserrat/packages/fuse-t.pkg",
            "/opt/homebrew/share/montserrat/packages/fuse-t.pkg"
        ]
        if !PrivilegeManager.isRoot {
            let currentDir = FileManager.default.currentDirectoryPath
            pkgCandidates.append("\(currentDir)/engines/packages/fuse-t.pkg")
        }
        let bundledPkg = pkgCandidates.first(where: { FileManager.default.fileExists(atPath: $0) })

        if let pkg = bundledPkg {
            print("Opening installer for FUSE-T package: \(pkg)...")
            let result = try CommandRunner.run("/usr/bin/open", arguments: [pkg])
            if result.isSuccess {
                print("Follow the macOS installer prompt to complete FUSE-T setup.")
            } else {
                print("Could not launch installer: \(result.stderr)")
            }
        } else {
            print("Bundled fuse-t.pkg not found. Please install via Homebrew:")
            print("  brew install --cask macos-fuse-t/homebrew-cask/fuse-t")
        }
    }
}

MontserratCLI.main()
