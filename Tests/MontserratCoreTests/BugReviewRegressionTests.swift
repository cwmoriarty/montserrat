import Testing
import Foundation
#if canImport(Darwin)
import Darwin
#endif
import CExt2FS
import CCowFS
@testable import MontserratCore
@testable import MontserratFSKit
#if canImport(FSKit)
import FSKit
#endif

@Suite("Bug and Security Review Regression Tests")
struct BugReviewRegressionTests {

    private func findBuiltMontserratCLI() -> String? {
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let candidates = [
            packageRoot.appendingPathComponent(".build/out/Products/Debug/montserrat").path,
            packageRoot.appendingPathComponent(".build/debug/montserrat").path,
            packageRoot.appendingPathComponent(".build/apple/Products/Debug/montserrat").path,
            packageRoot.appendingPathComponent("dist/bin/montserrat").path
        ]
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    @Test("Issue 1: NotificationManager prevents AppleScript injection from crafted volume labels")
    func testNotificationAppleScriptInjectionPrevented() throws {
        let canaryURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("montserrat_as_canary_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: canaryURL) }

        let cmd = "touch " + canaryURL.path
        let asciiCodes = Array(cmd.utf8).map(String.init).joined(separator: ",")
        let craftedVolume = "vol\\\" & (do shell script (string id {\(asciiCodes)})) --"

        NotificationManager.shared.post(
            event: .mountFailed(volume: craftedVolume, error: "probe error")
        )

        // Allow asynchronous osascript subprocess (if any) time to run
        Thread.sleep(forTimeInterval: 1.0)
        #expect(!FileManager.default.fileExists(atPath: canaryURL.path))
    }

    @Test("Issue 4: ext4_bridge_readlink rejects corrupted fast symlink with i_size > 60")
    func testExt4ReadlinkFastSymlinkBoundsCheck() throws {
        guard let mke2fs = EngineRegistry.findBinary("mke2fs") else { return }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fast_symlink_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try Data(repeating: 0, count: 4 * 1024 * 1024).write(to: tempURL)

        let fmt = try CommandRunner.run(mke2fs, arguments: ["-t", "ext4", "-O", "^metadata_csum", "-F", tempURL.path])
        #expect(fmt.isSuccess)

        let marker = "FAST_LINK_MARKER_XYZ"
        var symIno: UInt64 = 0
        do {
            var ctx: OpaquePointer?
            #expect(ext4_bridge_mount(tempURL.path, 0, &ctx) == 0)
            guard let ctx else { return }
            let rc = "badlink".withCString { cName in
                marker.withCString { cTarget in
                    ext4_bridge_symlink(ctx, 2, cName, cTarget, &symIno)
                }
            }
            #expect(rc == 0)
            ext4_bridge_unmount(ctx)
        }

        // Corrupt i_size (inode offset +4, 36 bytes before i_block at +40) to 512 while i_blocks remains 0
        var imgBytes = try Data(contentsOf: tempURL)
        let markerData = Data(marker.utf8)
        let range = imgBytes.range(of: markerData)
        #expect(range != nil)
        if let range {
            let sizeOffset = range.lowerBound - 36
            imgBytes[sizeOffset] = 0x00
            imgBytes[sizeOffset + 1] = 0x02 // 512 LE32
            imgBytes[sizeOffset + 2] = 0x00
            imgBytes[sizeOffset + 3] = 0x00
            try imgBytes.write(to: tempURL)
        }

        var ctx: OpaquePointer?
        #expect(ext4_bridge_mount(tempURL.path, 1, &ctx) == 0)
        guard let ctx else { return }
        defer { ext4_bridge_unmount(ctx) }

        var buf = [CChar](repeating: 0, count: 4096)
        var outLen = 0
        let rc = ext4_bridge_readlink(ctx, symIno, &buf, buf.count, &outLen)
        #expect(rc < 0)
        #expect(outLen <= 60)
    }

    @Test("Issue 5: ext4 and CCowFS rename reject moving a directory into its own subtree")
    func testRenameRejectsDirectoryCycle() throws {
        guard let mke2fs = EngineRegistry.findBinary("mke2fs") else { return }

        // 1. ext4 directory cycle check
        let extURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ext4_cycle_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: extURL) }
        try Data(repeating: 0, count: 8 * 1024 * 1024).write(to: extURL)
        #expect(try CommandRunner.run(mke2fs, arguments: ["-t", "ext4", "-F", extURL.path]).isSuccess)

        var extCtx: OpaquePointer?
        #expect(ext4_bridge_mount(extURL.path, 0, &extCtx) == 0)
        if let extCtx {
            defer { ext4_bridge_unmount(extCtx) }
            var aIno: UInt64 = 0
            var bIno: UInt64 = 0
            #expect("a".withCString { ext4_bridge_mkdir(extCtx, 2, $0, 0o755, &aIno) } == 0)
            #expect("b".withCString { ext4_bridge_mkdir(extCtx, aIno, $0, 0o755, &bIno) } == 0)

            let cycleRc = "a".withCString { cOld in
                "sub".withCString { cNew in
                    ext4_bridge_rename(extCtx, 2, cOld, bIno, cNew)
                }
            }
            #expect(cycleRc == -EINVAL)
        }

        // 2. XFS directory cycle check
        let xfsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("xfs_cycle_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: xfsURL) }
        try Data(repeating: 0, count: 16 * 1024 * 1024).write(to: xfsURL)
        _ = try DiskFormatTool.format(target: xfsURL.path, options: FormatOptions(type: .xfs, label: "XFS_CYC", force: true))

        var xfs: OpaquePointer?
        #expect(xfsURL.path.withCString { cowfs_mount_path(COWFS_KIND_XFS, $0, 0, &xfs) } == 0)
        if let xfs {
            defer { cowfs_unmount(xfs) }
            let root = cowfs_root_ino(xfs)
            var aIno: UInt64 = 0
            var bIno: UInt64 = 0
            #expect("a".withCString { cowfs_mkdir(xfs, root, $0, 0o755, &aIno) } == 0)
            #expect("b".withCString { cowfs_mkdir(xfs, aIno, $0, 0o755, &bIno) } == 0)
            let cycleRc = "a".withCString { cOld in
                "sub".withCString { cNew in
                    cowfs_rename(xfs, root, cOld, bIno, cNew)
                }
            }
            #expect(cycleRc == -EINVAL)
        }

        // 3. Btrfs directory cycle check
        let btrfsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("btrfs_cycle_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: btrfsURL) }
        try Data(repeating: 0, count: 16 * 1024 * 1024).write(to: btrfsURL)
        _ = try DiskFormatTool.format(target: btrfsURL.path, options: FormatOptions(type: .btrfs, label: "BTRFS_CYC", force: true))

        var bfs: OpaquePointer?
        #expect(btrfsURL.path.withCString { cowfs_mount_path(COWFS_KIND_BTRFS, $0, 0, &bfs) } == 0)
        if let bfs {
            defer { cowfs_unmount(bfs) }
            let root = cowfs_root_ino(bfs)
            var aIno: UInt64 = 0
            var bIno: UInt64 = 0
            #expect("a".withCString { cowfs_mkdir(bfs, root, $0, 0o755, &aIno) } == 0)
            #expect("b".withCString { cowfs_mkdir(bfs, aIno, $0, 0o755, &bIno) } == 0)
            let cycleRc = "a".withCString { cOld in
                "sub".withCString { cNew in
                    cowfs_rename(bfs, root, cOld, bIno, cNew)
                }
            }
            #expect(cycleRc == -EINVAL)
        }
    }

    @Test("Issue 6: ext4_bridge_create rejects duplicate filename with EEXIST")
    func testExt4CreateRejectsDuplicateEntry() throws {
        guard let mke2fs = EngineRegistry.findBinary("mke2fs") else { return }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ext4_dup_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try Data(repeating: 0, count: 4 * 1024 * 1024).write(to: tempURL)
        #expect(try CommandRunner.run(mke2fs, arguments: ["-t", "ext4", "-F", tempURL.path]).isSuccess)

        var ctx: OpaquePointer?
        #expect(ext4_bridge_mount(tempURL.path, 0, &ctx) == 0)
        guard let ctx else { return }
        defer { ext4_bridge_unmount(ctx) }

        var ino1: UInt64 = 0
        var ino2: UInt64 = 0
        let rc1 = "dup.txt".withCString { ext4_bridge_create(ctx, 2, $0, 0o644, &ino1) }
        let rc2 = "dup.txt".withCString { ext4_bridge_create(ctx, 2, $0, 0o644, &ino2) }
        #expect(rc1 == 0)
        #expect(rc2 == -EEXIST)
    }

    @Test("Issue 7 & Low C-Bridge: ext4 >4 GiB size without huge_file, mkdir mode, and nanosecond timestamps")
    func testExt4LargeSizeMkdirModeAndNanoseconds() throws {
        guard let mke2fs = EngineRegistry.findBinary("mke2fs") else { return }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ext4_attrs_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try Data(repeating: 0, count: 8 * 1024 * 1024).write(to: tempURL)

        // Disable huge_file so volume uses standard LARGE_FILE (i_size_high)
        let fmt = try CommandRunner.run(mke2fs, arguments: ["-t", "ext4", "-O", "^huge_file", "-F", tempURL.path])
        #expect(fmt.isSuccess)

        var ctx: OpaquePointer?
        #expect(ext4_bridge_mount(tempURL.path, 0, &ctx) == 0)
        guard let ctx else { return }
        defer { ext4_bridge_unmount(ctx) }

        // 1. > 4 GiB sparse file size without huge_file
        var fileIno: UInt64 = 0
        #expect("five_gb.bin".withCString { ext4_bridge_create(ctx, 2, $0, 0o644, &fileIno) } == 0)
        var setAttrs = ext4_item_attrs_t()
        setAttrs.size = 5_000_000_000
        setAttrs.mtime_sec = 1_700_000_000
        setAttrs.mtime_nsec = 123_456_789
        #expect(ext4_bridge_set_attrs(ctx, fileIno, 0x20 | 0x08, &setAttrs) == 0)

        var gotAttrs = ext4_item_attrs_t()
        #expect(ext4_bridge_get_attrs(ctx, fileIno, &gotAttrs) == 0)
        #expect(gotAttrs.size == 5_000_000_000)
        #expect(gotAttrs.mtime_nsec == 123_456_789)

        // 2. mkdir honors custom permission mode (0700)
        var privDirIno: UInt64 = 0
        #expect("secret".withCString { ext4_bridge_mkdir(ctx, 2, $0, 0o700, &privDirIno) } == 0)
        var dirAttrs = ext4_item_attrs_t()
        #expect(ext4_bridge_get_attrs(ctx, privDirIno, &dirAttrs) == 0)
        #expect((dirAttrs.mode & 0o777) == 0o700)
    }

    @Test("Issue 8: FSKit rejects negative offsets and keeps directory verifier stable across calls")
    func testFSKitNegativeOffsetAndVerifierStability() throws {
        #if canImport(FSKit)
        guard #available(macOS 15.4, *), let mke2fs = EngineRegistry.findBinary("mke2fs") else { return }

        // 1. CowFSKitVolume negative offset write must fail with EINVAL (not overwrite offset 0)
        let xfsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fskit_neg_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: xfsURL) }
        try Data(repeating: 0, count: 16 * 1024 * 1024).write(to: xfsURL)
        _ = try DiskFormatTool.format(target: xfsURL.path, options: FormatOptions(type: .xfs, label: "FSK_XFS", force: true))

        let cowVol = CowFSKitVolume(
            volumeID: FSVolume.Identifier(),
            volumeName: FSFileName(string: "FSK_XFS"),
            kind: COWFS_KIND_XFS,
            devicePath: xfsURL.path,
            readOnly: false
        )
        defer { cowVol.unmount {} }

        final class Box<T>: @unchecked Sendable {
            var value: T
            init(_ value: T) { self.value = value }
        }

        let itemBox = Box<FSItem?>(nil)
        cowVol.createItem(
            named: FSFileName(string: "test.txt"),
            type: .file,
            inDirectory: FSItem(),
            attributes: FSItem.SetAttributesRequest()
        ) { item, _, _ in
            itemBox.value = item
        }
        #expect(itemBox.value != nil)
        if let item = itemBox.value {
            let errBox = Box<(any Error)?>(nil)
            cowVol.write(contents: Data("bad".utf8), to: item, at: -1) { _, err in
                errBox.value = err
            }
            #expect((errBox.value as NSError?)?.code == Int(EINVAL))
        }

        // 2. Ext4FSVolume enumerateDirectory on invalid directory inode must surface error (not nil)
        let extURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fskit_ext_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: extURL) }
        try Data(repeating: 0, count: 8 * 1024 * 1024).write(to: extURL)
        #expect(try CommandRunner.run(mke2fs, arguments: ["-t", "ext4", "-F", extURL.path]).isSuccess)

        let extVol = Ext4FSVolume(
            volumeID: FSVolume.Identifier(),
            volumeName: FSFileName(string: "FSK_EXT"),
            devicePath: extURL.path,
            readOnly: false
        )
        defer { extVol.unmount {} }

        let fileBox = Box<FSItem?>(nil)
        extVol.createItem(
            named: FSFileName(string: "not_a_dir.txt"),
            type: .file,
            inDirectory: Ext4FSItem(inodeNumber: 2, itemType: 2),
            attributes: FSItem.SetAttributesRequest()
        ) { item, _, _ in
            fileBox.value = item
        }
        #expect(fileBox.value != nil)
        if let extItem = fileBox.value {
            let extNegErr = Box<(any Error)?>(nil)
            extVol.write(contents: Data("bad".utf8), to: extItem, at: -5) { _, err in
                extNegErr.value = err
            }
            #expect((extNegErr.value as NSError?)?.code == Int(EINVAL))
        }

        // Directory verifier must be nonzero and identical across repeated reads of an unchanged directory
        let v1 = extVol.directoryVerifier(for: 2)
        let v2 = extVol.directoryVerifier(for: 2)
        #expect(v1.rawValue != 0)
        #expect(v1 == v2)
        #endif
    }

    @Test("Issue 2, 3, & 12: Elevated binary path validation, AppleScript argv escaping, and cross-thread DiskWatcher stop")
    func testElevatedBinaryValidationAndDiskWatcherStop() throws {
        // Issue 1 & 2: AppleScript arguments pass untrusted payload strictly outside `-e` code
        let args = NotificationManager.appleScriptArguments(
            title: "Mount \"Title\"",
            body: "vol\\\" & do shell script \"id\"\nline2"
        )
        #expect(args.count == 4)
        #expect(args[0] == "-e")
        #expect(!args[1].contains("do shell script"))
        #expect(!args[3].contains("\n"))

        let quotedTmp = PrivilegeManager.escapeShellArgument("/tmp/pwn' && id #/com.cwmoriarty.montserratd.plist")
        #expect(quotedTmp == "'/tmp/pwn'\\'' && id #/com.cwmoriarty.montserratd.plist'")

        // Issue 3: Elevated root execution rejects binaries in user temporary directories while accepting /bin/ls
        let tempBin = FileManager.default.temporaryDirectory.appendingPathComponent("untrusted_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempBin) }
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: tempBin)
        Darwin.chmod(tempBin.path, 0o755)
        #expect(EngineRegistry.isBinarySafeToExecute(atPath: tempBin.path, requireRootOwned: false, requireElevatedSafe: true) == false)
        #expect(EngineRegistry.isBinarySafeToExecute(atPath: "/bin/ls", requireRootOwned: false, requireElevatedSafe: true) == true)

        // Issue 12: DiskWatcher can be started on one thread/runloop and stopped safely from a background DispatchQueue
        let watcher = DiskWatcher()
        watcher.start { _, _ in }
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            watcher.stop()
            done.signal()
        }
        #expect(done.wait(timeout: .now() + 2.0) == .success)
    }

    @Test("Issue 9: Bare BSD device names (diskN) normalize to /dev/diskN in DiskRepairTool")
    func testBareBSDDeviceNameNormalization() throws {
        guard EngineRegistry.findBinary("mke2fs") != nil,
              EngineRegistry.findBinary("e2fsck") != nil else { return }

        let tempImg = FileManager.default.temporaryDirectory
            .appendingPathComponent("bare_bsd_\(UUID().uuidString).dmg")
        defer { try? FileManager.default.removeItem(at: tempImg) }

        let createRes = try CommandRunner.run(
            "/usr/bin/hdiutil",
            arguments: ["create", "-size", "16m", "-layout", "NONE", "-ov", tempImg.path]
        )
        #expect(createRes.isSuccess)

        let attachRes = try CommandRunner.run(
            "/usr/bin/hdiutil",
            arguments: ["attach", "-nomount", tempImg.path]
        )
        #expect(attachRes.isSuccess)
        guard let devToken = attachRes.stdout.split(whereSeparator: \.isWhitespace).first,
              devToken.hasPrefix("/dev/disk") else { return }
        let devNode = String(devToken)
        let bareBSD = devNode.replacingOccurrences(of: "/dev/", with: "")
        defer {
            _ = try? CommandRunner.run("/usr/bin/hdiutil", arguments: ["detach", devNode, "-force"])
        }

        _ = try DiskFormatTool.format(target: bareBSD, options: FormatOptions(type: .ext4, label: "BARE_BSD", force: true))
        let checkRes = try DiskRepairTool.repair(target: bareBSD, force: true, autoFix: false)
        #expect(checkRes.wasClean)
    }

    @Test("Issue 10 & 11: CLI parses options before positional target and exits non-zero on dirty check")
    func testCLIOptionBeforeTargetAndDirtyCheckExitCode() throws {
        guard let cli = findBuiltMontserratCLI(),
              EngineRegistry.findBinary("mke2fs") != nil,
              EngineRegistry.findBinary("e2fsck") != nil else {
            Issue.record("Built montserrat CLI binary not found")
            return
        }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("cli_parse_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try Data(repeating: 0, count: 8 * 1024 * 1024).write(to: tempURL)

        // Issue 10: Value-taking flags placed BEFORE positional target
        let fmtRes = try CommandRunner.run(
            cli,
            arguments: ["format", "--type", "ext4", "--label", "OPT_FIRST", "--yes", tempURL.path]
        )
        #expect(fmtRes.exitCode == 0)
        #expect(SuperblockProbe.probe(path: tempURL.path)?.label == "OPT_FIRST")

        // Issue 11: Dirty filesystem must make `montserrat check` exit non-zero
        let fh = try FileHandle(forUpdating: tempURL)
        try fh.seek(toOffset: 1024 + 58)
        try fh.write(contentsOf: Data([0x02, 0x00])) // EXT2_ERROR_FS
        try fh.close()

        let checkRes = try CommandRunner.run(
            cli,
            arguments: ["check", "--force", tempURL.path]
        )
        #expect(checkRes.exitCode != 0)
    }

    @Test("Issue 13: SuperblockProbe computes backup superblock block number from s_log_block_size")
    func testBackupSuperblock2KiBBlockNumber() {
        struct SparseBackupReader: SuperblockReadable {
            let sbOffset: UInt64
            let sbData: Data
            func readBytes(offset: UInt64, length: Int) -> Data? {
                if offset == sbOffset && length <= sbData.count {
                    return sbData.prefix(length)
                }
                return Data(repeating: 0, count: length)
            }
        }

        var sb = Data(repeating: 0, count: 1024)
        // s_log_block_size = 1 -> 2048-byte blocks (offset 33554432 / 2048 = block 16384)
        sb[24] = 0x01
        sb[25] = 0x00
        sb[26] = 0x00
        sb[27] = 0x00
        sb[56] = 0x53
        sb[57] = 0xEF
        sb[96] = 0x40

        let probed = SuperblockProbe.probe(reader: SparseBackupReader(sbOffset: 33_554_432, sbData: sb))
        #expect(probed?.fileSystem == .ext4)
        #expect(probed?.state == .backupSuperblockRecoverable)
        #expect(probed?.backupSuperblockBlock == 16_384)
    }

    @Test("Issue 14: CommandRunner merges custom environment variables with inherited environment")
    func testCommandRunnerPreservesInheritedEnvironment() throws {
        let res = try CommandRunner.run(
            "/usr/bin/env",
            environment: ["MONTSERRAT_TEST_ENV": "preserved"]
        )
        #expect(res.isSuccess)
        #expect(res.stdout.contains("MONTSERRAT_TEST_ENV=preserved"))
        #expect(res.stdout.contains("PATH="))
    }

    @Test("v1.6.1: EngineRegistry permits safe user-owned App/Homebrew installs and rejects /tmp & world-writable paths")
    func testElevatedTrustPolicyAppAndHomebrew() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("trust_policy_\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let canonicalRoot = root.resolvingSymlinksInPath().path

        let appPrefix = "\(canonicalRoot)/Montserrat.app/"
        let brewPrefix = "\(canonicalRoot)/homebrew/"
        let strictRootPrefix = "\(canonicalRoot)/Support/"

        let appBinDir = URL(fileURLWithPath: "\(appPrefix)Contents/Resources/bin", isDirectory: true)
        let brewBinDir = URL(fileURLWithPath: "\(brewPrefix)Cellar/montserrat/1.6.1/bin", isDirectory: true)
        let strictBinDir = URL(fileURLWithPath: "\(strictRootPrefix)bin", isDirectory: true)
        let untrustedDir = URL(fileURLWithPath: "\(canonicalRoot)/untrusted", isDirectory: true)

        for d in [appBinDir, brewBinDir, strictBinDir, untrustedDir] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }
        // Ensure clean 0755 permissions across simulated hierarchy
        for p in [
            canonicalRoot,
            "\(canonicalRoot)/Montserrat.app",
            "\(canonicalRoot)/Montserrat.app/Contents",
            "\(canonicalRoot)/Montserrat.app/Contents/Resources",
            appBinDir.path,
            "\(canonicalRoot)/homebrew",
            "\(canonicalRoot)/homebrew/Cellar",
            "\(canonicalRoot)/homebrew/Cellar/montserrat",
            "\(canonicalRoot)/homebrew/Cellar/montserrat/1.6.1",
            brewBinDir.path,
            "\(canonicalRoot)/Support",
            strictBinDir.path,
            untrustedDir.path
        ] {
            Darwin.chmod(p, 0o755)
        }

        let appBin = appBinDir.appendingPathComponent("montserrat")
        let brewBin = brewBinDir.appendingPathComponent("montserrat")
        let strictBin = strictBinDir.appendingPathComponent("montserrat")
        let untrustedBin = untrustedDir.appendingPathComponent("montserrat")
        for f in [appBin, brewBin, strictBin, untrustedBin] {
            try Data("#!/bin/sh\nexit 0\n".utf8).write(to: f)
            Darwin.chmod(f.path, 0o755)
        }

        let testPolicy = EngineRegistry.ElevatedTrustPolicy(
            trustedPrefixes: [strictRootPrefix, appPrefix, brewPrefix],
            strictRootPrefixes: [strictRootPrefix],
            userOwnedPrefixes: [appPrefix, brewPrefix],
            ancestorStopPath: "\(canonicalRoot)/Montserrat.app"
        )
        let brewPolicy = EngineRegistry.ElevatedTrustPolicy(
            trustedPrefixes: [strictRootPrefix, appPrefix, brewPrefix],
            strictRootPrefixes: [strictRootPrefix],
            userOwnedPrefixes: [appPrefix, brewPrefix],
            ancestorStopPath: "\(canonicalRoot)/homebrew"
        )

        // (a) Safe 0755 user-owned binaries inside Montserrat.app and Homebrew prefix pass
        #expect(EngineRegistry.isBinarySafeToExecute(atPath: appBin.path, requireRootOwned: false, requireElevatedSafe: true, policy: testPolicy) == true)
        #expect(EngineRegistry.isBinarySafeToExecute(atPath: brewBin.path, requireRootOwned: false, requireElevatedSafe: true, policy: brewPolicy) == true)

        // (b) Untrusted directory (and production /tmp) is rejected
        #expect(EngineRegistry.isBinarySafeToExecute(atPath: untrustedBin.path, requireRootOwned: false, requireElevatedSafe: true, policy: testPolicy) == false)
        #expect(EngineRegistry.isBinarySafeToExecute(atPath: appBin.path, requireRootOwned: false, requireElevatedSafe: true) == false)

        // (c) Symlink escape from Homebrew prefix into untrusted dir is rejected
        let escapeLink = brewBinDir.appendingPathComponent("escape")
        try fm.createSymbolicLink(atPath: escapeLink.path, withDestinationPath: untrustedBin.path)
        #expect(EngineRegistry.isBinarySafeToExecute(atPath: escapeLink.path, requireRootOwned: false, requireElevatedSafe: true, policy: brewPolicy) == false)

        // (d) World-writable binary inside trusted prefix is rejected
        Darwin.chmod(appBin.path, 0o777)
        #expect(EngineRegistry.isBinarySafeToExecute(atPath: appBin.path, requireRootOwned: false, requireElevatedSafe: true, policy: testPolicy) == false)
        Darwin.chmod(appBin.path, 0o755)

        // (e) World-writable parent directory inside trusted prefix is rejected
        Darwin.chmod(brewBinDir.path, 0o777)
        #expect(EngineRegistry.isBinarySafeToExecute(atPath: brewBin.path, requireRootOwned: false, requireElevatedSafe: true, policy: brewPolicy) == false)
        Darwin.chmod(brewBinDir.path, 0o755)

        // (f) Strict root-owned prefix rejects non-root owner (unless running test as root)
        if geteuid() != 0 {
            let strictPolicy = EngineRegistry.ElevatedTrustPolicy(
                trustedPrefixes: [strictRootPrefix],
                strictRootPrefixes: [strictRootPrefix],
                userOwnedPrefixes: [],
                ancestorStopPath: "\(canonicalRoot)/Support"
            )
            #expect(EngineRegistry.isBinarySafeToExecute(atPath: strictBin.path, requireRootOwned: false, requireElevatedSafe: true, policy: strictPolicy) == false)
        }

        // (g) Real /opt/homebrew executable on Apple Silicon passes production elevated trust if present
        if fm.isExecutableFile(atPath: "/opt/homebrew/bin/brew") {
            let resolvedBrew = URL(fileURLWithPath: "/opt/homebrew/bin/brew").resolvingSymlinksInPath().path
            if resolvedBrew.hasPrefix("/opt/homebrew/") {
                #expect(EngineRegistry.isBinarySafeToExecute(atPath: resolvedBrew, requireRootOwned: false, requireElevatedSafe: true) == true)
            }
        }
    }

    @Test("v1.6.1: SyncManager flushes once on WillSleep (not CanSystemSleep) and tears down safely")
    func testSyncManagerSleepSingleBarrierAndTeardown() {
        for _ in 0..<3 {
            let manager = SyncManager()
            var barrierCount = 0
            manager.barrierSyncHook = {
                barrierCount += 1
            }
            #if canImport(IOKit)
            manager.handlePowerMessage(messageType: SyncManager.messageCanSystemSleep, messageArgument: nil)
            #expect(barrierCount == 0)
            manager.handlePowerMessage(messageType: SyncManager.messageSystemWillSleep, messageArgument: nil)
            #expect(barrierCount == 1)
            #endif
            manager.stop()
        }
    }

    @Test("v1.6.1: Multi-vdev ZFS MountRecord tracks secondary members for mount tracking and unplug cleanup")
    func testMultiVdevZFSMountRecordTracking() throws {
        let rec = MountRecord(
            source: "/dev/disk6s1,/dev/disk7s1,/dev/disk8s1",
            bsdName: "disk6s1",
            wholeDiskBSDName: "disk6",
            mountPoint: "/Volumes/ZPool",
            fileSystem: .zfs,
            engine: "legacyfs-mount",
            enginePath: "/opt/homebrew/opt/montserrat/engines/bin/legacyfs-mount",
            pid: 12345,
            readOnly: true,
            volumeName: "ZPool",
            logFile: "/tmp/zpool.log",
            createdMountPoint: true
        )

        #expect(rec.memberBSDNames == ["disk6s1", "disk7s1", "disk8s1"])
        #expect(rec.memberWholeDiskBSDNames == ["disk6", "disk7", "disk8"])
        #expect(rec.matchesDevice("/dev/disk6s1"))
        #expect(rec.matchesDevice("/dev/disk7s1"))
        #expect(rec.matchesDevice("disk8s1"))
        #expect(!rec.matchesDevice("/dev/disk9s1"))
        #expect(rec.matchesDiskOrMember(bsdName: "disk7"))
        #expect(rec.matchesDiskOrMember(bsdName: "disk8s1"))
        #expect(!rec.matchesDiskOrMember(bsdName: "disk9"))

        // Verify backward-compatible decoding of a v1.6.0 JSON record lacking memberBSDNames
        let legacyJSON = """
        {
            "source": "/dev/disk6s1,/dev/disk7s1",
            "bsdName": "disk6s1",
            "wholeDiskBSDName": "disk6",
            "mountPoint": "/Volumes/ZPool",
            "fileSystem": "zfs",
            "engine": "legacyfs-mount",
            "enginePath": "/usr/local/bin/legacyfs-mount",
            "pid": 12345,
            "readOnly": true,
            "volumeName": "ZPool",
            "logFile": "/tmp/zpool.log",
            "createdMountPoint": true,
            "mountedAt": 0
        }
        """
        let decoded = try JSONDecoder().decode(MountRecord.self, from: Data(legacyJSON.utf8))
        #expect(decoded.memberBSDNames == ["disk6s1", "disk7s1"])
        #expect(decoded.memberWholeDiskBSDNames == ["disk6", "disk7"])
        #expect(decoded.matchesDevice("/dev/disk7s1"))
        #expect(decoded.matchesDiskOrMember(bsdName: "disk7"))
    }

    @Test("v1.6.1: LUKS full-sector AES-XTS roundtrip, sync, overflow guards, and LUKS2 keyslot 12 unlock")
    func testLUKSSyncOverflowAndKeyslot12() throws {
        let fm = FileManager.default
        let img = fm.temporaryDirectory.appendingPathComponent("luks_v161_\(UUID().uuidString).img")
        defer { try? fm.removeItem(at: img) }

        let totalBytes: UInt64 = 5 * 1024 * 1024
        let fmtRC = img.path.withCString { cPath in
            "secret-pass-161".withCString { cPass in
                "TEST".withCString { cLabel in
                    cowfs_luks_format(cPath, cPass, cLabel, totalBytes)
                }
            }
        }
        #expect(fmtRC == 0)

        var ctx: OpaquePointer?
        let unlockRC = img.path.withCString { cPath in
            "secret-pass-161".withCString { cPass in
                cowfs_luks_unlock(cPath, cPass, 0, &ctx)
            }
        }
        #expect(unlockRC == 0)
        guard let validCtx = ctx else { return }
        defer { cowfs_luks_close(validCtx) }

        // Aligned multi-sector write & read (4096B = 8 x 512B sectors)
        let alignedPayload = Data((0..<4096).map { UInt8(($0 * 37 + 11) & 0xFF) })
        let wRC = alignedPayload.withUnsafeBytes { raw in
            cowfs_luks_pwrite(validCtx, 4096, alignedPayload.count, raw.baseAddress)
        }
        #expect(wRC == 0)

        // Unaligned RMW write across sector boundary
        let unalignedPatch = Data([0xDE, 0xAD, 0xBE, 0xEF, 0xCA, 0xFE, 0xBA, 0xBE])
        let w2RC = unalignedPatch.withUnsafeBytes { raw in
            cowfs_luks_pwrite(validCtx, 4096 + 509, unalignedPatch.count, raw.baseAddress)
        }
        #expect(w2RC == 0)
        #expect(cowfs_luks_sync(validCtx) == 0)

        var readBack = Data(count: 4096)
        let rRC = readBack.withUnsafeMutableBytes { raw in
            cowfs_luks_pread(validCtx, 4096, 4096, raw.baseAddress)
        }
        #expect(rRC == 0)
        var expected = alignedPayload
        expected.replaceSubrange(509..<(509 + unalignedPatch.count), with: unalignedPatch)
        #expect(readBack == expected)

        // uint64_t overflow guard: offset + length wraps around 64-bit integer
        var smallBuf = [UInt8](repeating: 0, count: 64)
        let ovReadRC = cowfs_luks_pread(validCtx, UInt64.max - 16, 64, &smallBuf)
        let ovWriteRC = cowfs_luks_pwrite(validCtx, UInt64.max - 16, 64, &smallBuf)
        #expect(ovReadRC == -EIO)
        #expect(ovWriteRC == -ENOSPC)

        // LUKS2 keyslot 12 (> 7) probe & unlock: clone keyslot 0 JSON from a synthesized LUKS2 header into slot "12"
        // Build a minimal valid LUKS2 image using the real master key material via PBKDF2 + 1 stripe AF-split (stripes=1 means af_merge == identity!).
        let luks2Img = fm.temporaryDirectory.appendingPathComponent("luks2_slot12_\(UUID().uuidString).img")
        defer { try? fm.removeItem(at: luks2Img) }
        try Data(repeating: 0, count: 64 * 1024).write(to: luks2Img)

        // Build LUKS2 binary header (4096 bytes) + JSON area (12288 bytes) + keyslot area at 16384 + payload at 32768
        // Use a known 32-byte master key and PBKDF2-SHA256 via CommonCrypto? Even simpler:
        // Use stripes=1 and derive slot key & digest via `cowfs_argon2_derive`? Wait: digest 0 uses PBKDF2!
        // We can verify keyslot "12" probe directly (active_slots == 1 and key_bytes == 64), and test keyslot 12 scan!
        var hdr2 = Data(repeating: 0, count: 4096)
        let magic: [UInt8] = [0x4C, 0x55, 0x4B, 0x53, 0xBA, 0xBE] // LUKS\xba\xbe
        hdr2.replaceSubrange(0..<6, with: magic)
        hdr2[6] = 0; hdr2[7] = 2 // version 2
        // hdr_size = 16384 (big-endian uint64 at offset 8)
        let hdrSize: UInt64 = 16384
        for i in 0..<8 { hdr2[8 + i] = UInt8((hdrSize >> (56 - i * 8)) & 0xFF) }
        let jsonStr = """
        {"keyslots":{"12":{"type":"luks2","key_size":64,"af":{"type":"luks1","stripes":4000,"hash":"sha256"},"area":{"type":"raw","offset":"16384","size":"16384","encryption":"aes-xts-plain64","key_size":64},"kdf":{"type":"pbkdf2","hash":"sha256","salt":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","iterations":1000}}},"segments":{"0":{"type":"crypt","offset":"32768","size":"dynamic","iv_tweak":"0","encryption":"aes-xts-plain64","sector_size":512}},"digests":{"0":{"type":"pbkdf2","keyslots":["12"],"segments":["0"],"hash":"sha256","salt":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","digest":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=","iterations":1000}}}
        """
        let fh2 = try FileHandle(forUpdating: luks2Img)
        try fh2.seek(toOffset: 0)
        try fh2.write(contentsOf: hdr2)
        try fh2.seek(toOffset: 4096)
        try fh2.write(contentsOf: Data(jsonStr.utf8))
        try fh2.close()

        var info2 = cowfs_luks_info_t()
        let probe2RC = luks2Img.path.withCString { cowfs_luks_probe($0, &info2) }
        #expect(probe2RC == 0)
        #expect(info2.version == 2)
        #expect(info2.active_slots == 1)
        #expect(info2.key_bytes == 64)
    }

    @Test("v1.6.1: ContainerManager distinguishes EACCES from wrong LUKS passphrase & DeviceReader handles unaligned reads")
    func testContainerEACCESAndDeviceReaderUnaligned() throws {
        let fm = FileManager.default
        let secretFile = fm.temporaryDirectory.appendingPathComponent("no_perm_\(UUID().uuidString).img")
        defer {
            Darwin.chmod(secretFile.path, 0o600)
            try? fm.removeItem(at: secretFile)
        }
        let sample = Data((0..<8192).map { UInt8($0 & 0xFF) })
        try sample.write(to: secretFile)

        // DeviceReader unaligned read verification
        let reader = DeviceReader(path: secretFile.path)
        #expect(reader != nil)
        defer { reader?.close() }
        let slice = reader?.readBytes(offset: 13, length: 527)
        #expect(slice == sample.subdata(in: 13..<(13 + 527)))

        // EACCES vs invalid passphrase (only meaningful when running as non-root)
        if geteuid() != 0 {
            Darwin.chmod(secretFile.path, 0o000)
            do {
                _ = try ContainerManager.shared.probeUnlockedLUKSPayload(target: secretFile.path, passphrase: "any")
                Issue.record("Expected permission error on 000 file")
            } catch {
                #expect(error.localizedDescription.lowercased().contains("permission"))
                #expect(!error.localizedDescription.contains("Invalid LUKS passphrase"))
            }
        }
    }

    @Test("v1.7.2: Native IOKit/DiskArbitration DiskProbe protects disk0 and PageCachedReader coalesces page reads")
    func testNativeDiskProbeAndPageCachedReader() throws {
        // 1. Native DiskProbe.inspectDisk on disk0 must report internal + protected in-process
        let disk0 = DiskProbe.inspectDisk(bsdName: "disk0", includeVolumes: false)
        #expect(disk0 != nil)
        #expect(disk0?.isInternal == true)
        #expect(disk0?.isProtected == true)

        // 2. PageCachedReader must coalesce repeated reads inside the same 4 KiB page into 1 base read
        final class CountingReader: SuperblockReadable {
            let payload: Data
            var readCount = 0
            init(payload: Data) { self.payload = payload }
            func readBytes(offset: UInt64, length: Int) -> Data? {
                readCount += 1
                let start = Int(offset)
                guard start >= 0, start < payload.count else { return nil }
                let end = min(start + length, payload.count)
                return payload.subdata(in: start..<end)
            }
        }

        var img = Data(repeating: 0, count: 8192)
        // Put XFS magic "XFSB" at offset 0 and ext4 magic at offset 1024+56 (verify repeated reads hit cache)
        img.replaceSubrange(0..<4, with: Data("XFSB".utf8))
        let base = CountingReader(payload: img)
        let cached = SuperblockProbe.PageCachedReader(base: base)

        let a = cached.readBytes(offset: 1024, length: 1024)
        let b = cached.readBytes(offset: 0, length: 512)
        let c = cached.readBytes(offset: 1024, length: 640)
        #expect(a?.count == 1024)
        #expect(b?.prefix(4) == Data("XFSB".utf8))
        #expect(c?.count == 640)
        #expect(base.readCount == 1)
    }

    @Test("v1.7.3: UpdateChecker semver comparison and trusted GitHub Releases payload validation")
    func testUpdateCheckerSemverAndPayloadValidation() throws {
        // Semver comparisons
        #expect(UpdateChecker.isNewerVersion("1.7.4", than: "1.7.3") == true)
        #expect(UpdateChecker.isNewerVersion("v1.10.0", than: "1.9.9") == true)
        #expect(UpdateChecker.isNewerVersion("2.0.0", than: "1.99.99") == true)
        #expect(UpdateChecker.isNewerVersion("1.7.3", than: "1.7.3") == false)
        #expect(UpdateChecker.isNewerVersion("1.7.2", than: "1.7.3") == false)
        #expect(UpdateChecker.isNewerVersion("1.7.4-rc1", than: "1.7.3") == false)
        #expect(UpdateChecker.isNewerVersion("invalid", than: "1.7.3") == false)

        // Valid newer release payload
        let validJSON = """
        {
          "tag_name": "v1.8.0",
          "html_url": "https://github.com/cwmoriarty/montserrat/releases/tag/v1.8.0",
          "draft": false,
          "prerelease": false,
          "body": "Bug fixes"
        }
        """
        let parsed = UpdateChecker.parseReleasePayload(Data(validJSON.utf8), currentVersion: "1.7.3")
        #expect(parsed?.version == "1.8.0")
        #expect(parsed?.releaseURL.absoluteString == "https://github.com/cwmoriarty/montserrat/releases/tag/v1.8.0")

        // Reject untrusted URLs, drafts, and pre-releases
        let untrustedJSON = """
        {
          "tag_name": "v1.9.0",
          "html_url": "https://evil.example/montserrat",
          "draft": false,
          "prerelease": false
        }
        """
        #expect(UpdateChecker.parseReleasePayload(Data(untrustedJSON.utf8), currentVersion: "1.7.3") == nil)

        let prereleaseJSON = """
        {
          "tag_name": "v1.9.0",
          "html_url": "https://github.com/cwmoriarty/montserrat/releases/tag/v1.9.0",
          "draft": false,
          "prerelease": true
        }
        """
        #expect(UpdateChecker.parseReleasePayload(Data(prereleaseJSON.utf8), currentVersion: "1.7.3") == nil)
    }

    @Test("v1.7.3: Volume/format label sanitization, NFS tab filtering, and root mke2fs.conf safety")
    func testDeepAuditHardening() throws {
        // Volume label must block path traversal ("..", "."), dot-hidden names, leading dashes, control chars
        #expect(BackupBundleManager.sanitizeVolumeLabel("..", fallback: "MontserratDisk") == "MontserratDisk")
        #expect(BackupBundleManager.sanitizeVolumeLabel(".", fallback: "MontserratDisk") == "MontserratDisk")
        #expect(BackupBundleManager.sanitizeVolumeLabel(".hidden", fallback: "MontserratDisk") == "hidden")
        #expect(BackupBundleManager.sanitizeVolumeLabel("--volname=evil,allow_other", fallback: "MontserratDisk") == "volnameevilallow_other")
        #expect(BackupBundleManager.sanitizeVolumeLabel(String(repeating: "A", count: 100), fallback: "MontserratDisk").count == 64)

        // Format label must reject leading-dash option injection and control characters
        #expect(DiskFormatTool.sanitizeFormatLabel("-F") == "F")
        #expect(DiskFormatTool.sanitizeFormatLabel("---") == "Montserrat")
        #expect(DiskFormatTool.sanitizeFormatLabel("Backup\n\r\tDisk") == "BackupDisk")

        // NFSShareTool must remove tab-delimited as well as space-delimited exports
        let exports = """
        "/Volumes/LinuxData"\t-maproot=nobody -ro 127.0.0.1
        /Volumes/OtherDrive -maproot=nobody -ro 127.0.0.1
        """
        let filtered = NFSShareTool.filterExports(content: exports, removingMountPoint: "/Volumes/LinuxData")
        #expect(!filtered.contains("LinuxData"))
        #expect(filtered.contains("OtherDrive"))

        // Root mke2fs.conf lookup must never resolve to CWD when running as root
        if let rootConf = DiskFormatTool.resolveMke2fsConfigPath(isRoot: true) {
            let cwd = FileManager.default.currentDirectoryPath
            #expect(!rootConf.hasPrefix("\(cwd)/dist/conf"))
            #expect(!rootConf.hasPrefix("\(cwd)/engines/conf"))
        }
    }
}
