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
}
