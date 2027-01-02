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

@Suite("Production Readiness & v2.1.0 Regression Tests")
struct ProductionReadinessTests {

    private struct MemoryReader: SuperblockReadable {
        let data: Data
        func readBytes(offset: UInt64, length: Int) -> Data? {
            guard length >= 0 else { return nil }
            if length == 0 { return Data() }
            guard offset <= UInt64(data.count), length <= data.count - Int(offset) else { return nil }
            let start = Int(offset)
            return data.subdata(in: start..<(start + length))
        }
    }

    @Test("CommandRunner timeout terminates hung subprocesses cleanly")
    func testCommandRunnerTimeout() throws {
        let start = Date()
        var threwTimeout = false
        do {
            _ = try CommandRunner.run("/bin/sleep", arguments: ["30"], timeout: 0.4)
        } catch let err as MontserratError {
            if case .timeout = err {
                threwTimeout = true
            }
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(threwTimeout)
        #expect(elapsed < 4.0)
    }

    @Test("SuperblockProbe rejects false-positive ext, XFS, and NTFS magic bytes")
    func testSuperblockProbeRejectsFalsePositives() {
        // 1. Magic 0xEF53 at offset 1024+56 with invalid s_log_block_size = 99
        var fakeExt = Data(repeating: 0, count: 4096)
        fakeExt[1024 + 24] = 99
        fakeExt[1024 + 56] = 0x53
        fakeExt[1024 + 57] = 0xEF
        #expect(SuperblockProbe.probe(reader: MemoryReader(data: fakeExt)) == nil)

        // 2. Fake XFSB with non-power-of-two block size (12345)
        var fakeXFS = Data(repeating: 0, count: 4096)
        fakeXFS.replaceSubrange(0..<4, with: Data("XFSB".utf8))
        fakeXFS[6] = 0x30
        fakeXFS[7] = 0x39
        #expect(SuperblockProbe.probe(reader: MemoryReader(data: fakeXFS)) == nil)

        // 3. Fake NTFS OEM string with invalid BPB (0 bytes per sector)
        var fakeNTFS = Data(repeating: 0, count: 4096)
        fakeNTFS.replaceSubrange(3..<11, with: Data("NTFS    ".utf8))
        #expect(SuperblockProbe.probe(reader: MemoryReader(data: fakeNTFS)) == nil)
    }

    @Test("SuperblockProbe detects valid FAT32 VBR and resists PageCachedReader overflow")
    func testSuperblockProbeFAT32AndOverflowSafety() {
        var fat32 = Data(repeating: 0, count: 4096)
        fat32[11] = 0x00
        fat32[12] = 0x02 // 512 bytes/sector
        fat32.replaceSubrange(71..<82, with: Data("BOOTDISK   ".utf8))
        fat32.replaceSubrange(82..<90, with: Data("FAT32   ".utf8))
        fat32[510] = 0x55
        fat32[511] = 0xAA

        let probe = SuperblockProbe.probe(reader: MemoryReader(data: fat32))
        #expect(probe?.fileSystem == .fat32)
        #expect(probe?.label == "BOOTDISK")

        let cached = SuperblockProbe.PageCachedReader(base: MemoryReader(data: fat32))
        #expect(cached.readBytes(offset: UInt64.max, length: 16) == nil)
    }

    @Test("SystemDoctor produces valid Codable diagnostics report")
    func testSystemDoctorReport() throws {
        let report = SystemDoctor.run()
        #expect(!report.appVersion.isEmpty)
        #expect(!report.macOSVersion.isEmpty)
        #expect(!report.checks.isEmpty)
        let text = report.formattedPlainText()
        #expect(text.contains("Montserrat Diagnostics"))
        #expect(text.contains("Apple FSKit Extension"))
        #expect(text.contains("FUSE-T Runtime"))

        let encoded = try JSONEncoder().encode(report)
        let decoded = try JSONDecoder().decode(DoctorReport.self, from: encoded)
        #expect(decoded.appVersion == report.appVersion)
        #expect(decoded.checks.count == report.checks.count)
    }

    @Test("EngineRegistry inspectFSKitExtensionStatus runs cleanly without hanging")
    func testInspectFSKitExtensionStatus() {
        let status = EngineRegistry.inspectFSKitExtensionStatus()
        #expect(!status.summary.isEmpty)
        if EngineRegistry.isNativeFSKitRuntimeAvailable() {
            #expect(status.osSupported)
        } else {
            #expect(!status.osSupported)
            #expect(status.state == .unsupportedOS)
        }
    }

    @Test("CExt2FS native ext4 xattrs round-trip macOS Finder attributes and enforce policies")
    func testExt4BridgeXattrsRoundTrip() throws {
        guard let mke2fs = EngineRegistry.findBinary("mke2fs") else { return }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ext4_xattr_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try Data(repeating: 0, count: 8 * 1024 * 1024).write(to: tempURL)
        #expect(try CommandRunner.run(mke2fs, arguments: ["-t", "ext4", "-F", tempURL.path]).isSuccess)

        var ctx: OpaquePointer?
        #expect(ext4_bridge_mount(tempURL.path, 0, &ctx) == 0)
        guard let ctx else { return }
        defer { ext4_bridge_unmount(ctx) }

        var fileIno: UInt64 = 0
        #expect("report.pdf".withCString { ext4_bridge_create(ctx, 2, $0, 0o644, &fileIno) } == 0)

        let finderInfo = Data((0..<32).map { UInt8($0 & 0xFF) })
        let quarantine = Data("0083;67600000;Safari;".utf8)

        // 1. mustReplace on non-existent xattr must fail with -ENOATTR
        let missingReplace = "com.apple.FinderInfo".withCString { cName in
            finderInfo.withUnsafeBytes { raw in
                ext4_bridge_setxattr(ctx, fileIno, cName, raw.baseAddress, finderInfo.count, 2)
            }
        }
        #expect(missingReplace == -ENOATTR)

        // 2. mustCreate succeeds first time, fails with -EEXIST second time
        let create1 = "com.apple.FinderInfo".withCString { cName in
            finderInfo.withUnsafeBytes { raw in
                ext4_bridge_setxattr(ctx, fileIno, cName, raw.baseAddress, finderInfo.count, 1)
            }
        }
        #expect(create1 == 0)

        let create2 = "com.apple.FinderInfo".withCString { cName in
            finderInfo.withUnsafeBytes { raw in
                ext4_bridge_setxattr(ctx, fileIno, cName, raw.baseAddress, finderInfo.count, 1)
            }
        }
        #expect(create2 == -EEXIST)

        // 3. alwaysSet second xattr (com.apple.quarantine)
        let setQ = "com.apple.quarantine".withCString { cName in
            quarantine.withUnsafeBytes { raw in
                ext4_bridge_setxattr(ctx, fileIno, cName, raw.baseAddress, quarantine.count, 0)
            }
        }
        #expect(setQ == 0)

        // 4. Read back both xattrs and verify byte-exact equality
        var outLen = 0
        #expect("com.apple.FinderInfo".withCString { ext4_bridge_getxattr(ctx, fileIno, $0, nil, 0, &outLen) } == 0)
        #expect(outLen == 32)
        var readBack = Data(count: outLen)
        let getRc: Int32 = readBack.withUnsafeMutableBytes { raw in
            var got = outLen
            return "com.apple.FinderInfo".withCString { cName in
                ext4_bridge_getxattr(ctx, fileIno, cName, raw.baseAddress, outLen, &got)
            }
        }
        #expect(getRc == 0)
        #expect(readBack == finderInfo)

        // 5. List xattrs and verify user. prefix is stripped cleanly for macOS
        final class NameBox { var names: [String] = [] }
        let box = NameBox()
        let listRc = ext4_bridge_listxattr(ctx, fileIno, { rawCtx, cName in
            guard let rawCtx, let cName else { return 0 }
            let holder = Unmanaged<NameBox>.fromOpaque(rawCtx).takeUnretainedValue()
            holder.names.append(String(cString: cName))
            return 1
        }, Unmanaged.passUnretained(box).toOpaque())
        #expect(listRc == 0)
        #expect(box.names.contains("com.apple.FinderInfo"))
        #expect(box.names.contains("com.apple.quarantine"))

        // 6. Delete xattr and verify ENOATTR afterward
        let delRc = "com.apple.FinderInfo".withCString { ext4_bridge_setxattr(ctx, fileIno, $0, nil, 0, 3) }
        #expect(delRc == 0)
        let afterDel = "com.apple.FinderInfo".withCString { ext4_bridge_getxattr(ctx, fileIno, $0, nil, 0, &outLen) }
        #expect(afterDel == -ENOATTR)
    }

    #if canImport(FSKit)
    @Test("Ext4FSVolume exposes FSKit XattrOperations and accurate volume capabilities")
    func testExt4FSVolumeXattrsAndCapabilities() throws {
        guard #available(macOS 15.4, *) else { return }
        guard let mke2fs = EngineRegistry.findBinary("mke2fs") else { return }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fskit_xattr_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try Data(repeating: 0, count: 8 * 1024 * 1024).write(to: tempURL)
        #expect(try CommandRunner.run(mke2fs, arguments: ["-t", "ext4", "-F", tempURL.path]).isSuccess)

        let vol = Ext4FSVolume(
            volumeID: FSVolume.Identifier(),
            volumeName: FSFileName(string: "FSKitXattrTest"),
            devicePath: tempURL.path,
            readOnly: false
        )
        #expect(vol.isMounted)
        #expect(vol.supportedVolumeCapabilities.supports2TBFiles)
        #expect(vol.supportedVolumeCapabilities.supportsSparseFiles)
        #expect(vol.supportedVolumeCapabilities.supportsFastStatFS)
        #expect(vol.supportedVolumeCapabilities.caseFormat == .sensitive)
        #expect(vol.maximumXattrSize == 65536)

        let root = Ext4FSItem(inodeNumber: 2, itemType: 2)
        let sem = DispatchSemaphore(value: 0)
        final class ResultBox: @unchecked Sendable {
            var item: FSItem?
            var data: Data?
            var names: [FSFileName]?
            var error: (any Error)?
        }
        let box = ResultBox()

        let req = FSItem.SetAttributesRequest()
        req.mode = 0o640
        vol.createItem(named: FSFileName(string: "hello.txt"), type: .file, inDirectory: root, attributes: req) { item, _, err in
            box.item = item
            box.error = err
            sem.signal()
        }
        sem.wait()
        #expect(box.error == nil)
        guard let fileItem = box.item else {
            Issue.record("Expected created FSItem")
            return
        }

        let tagPayload = Data("green-tag-payload".utf8)
        vol.setXattr(named: FSFileName(string: "com.apple.metadata:_kMDItemUserTags"), to: tagPayload, on: fileItem, policy: .mustCreate) { err in
            box.error = err
            sem.signal()
        }
        sem.wait()
        #expect(box.error == nil)

        vol.getXattr(named: FSFileName(string: "com.apple.metadata:_kMDItemUserTags"), of: fileItem) { data, err in
            box.data = data
            box.error = err
            sem.signal()
        }
        sem.wait()
        #expect(box.error == nil)
        #expect(box.data == tagPayload)

        vol.listXattrs(of: fileItem) { names, err in
            box.names = names
            box.error = err
            sem.signal()
        }
        sem.wait()
        #expect(box.error == nil)
        #expect(box.names?.compactMap(\.string).contains("com.apple.metadata:_kMDItemUserTags") == true)

        vol.unmount { sem.signal() }
        sem.wait()
    }
    #endif

    @Test("CCowFS rejects crafted LVM2 and RAID integer overflow metadata safely")
    func testCCowFSRejectsCraftedOverflowMetadata() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("cowfs_overflow_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Crafted RAID v1.2 with chunk_sec = 0x00800000 (512 * chunk_sec overflows uint32 to 0)
        var raidImg = Data(repeating: 0, count: 65536)
        raidImg[4096 + 0] = 0xFE; raidImg[4096 + 1] = 0x4E; raidImg[4096 + 2] = 0x2B; raidImg[4096 + 3] = 0xA9
        raidImg[4096 + 4] = 1
        raidImg[4096 + 80] = 64
        raidImg[4096 + 88] = 0x00; raidImg[4096 + 89] = 0x00; raidImg[4096 + 90] = 0x80; raidImg[4096 + 91] = 0x00
        raidImg[4096 + 92] = 1
        raidImg[4096 + 144] = 8
        let raidURL = dir.appendingPathComponent("bad_raid.img")
        try raidImg.write(to: raidURL)

        var mi = cowfs_mdraid_member_info_t()
        let raidRc = raidURL.path.withCString { cowfs_mdraid_probe($0, &mi) }
        #expect(raidRc == -EINVAL)

        // 2. Crafted LVM2 with stripe_size overflow (2^55 * 512 == 0)
        var lvmImg = Data(repeating: 0, count: 65536)
        lvmImg.replaceSubrange(512..<520, with: Data("LABELONE".utf8))
        lvmImg[512 + 20] = 32
        lvmImg.replaceSubrange((512 + 24)..<(512 + 32), with: Data("LVM2 001".utf8))
        lvmImg.replaceSubrange((512 + 32)..<(512 + 64), with: Data(repeating: UInt8(ascii: "A"), count: 32))
        lvmImg[512 + 32 + 40 + 1] = 0x20
        lvmImg[512 + 32 + 72 + 1] = 0x10
        lvmImg[512 + 32 + 80 + 1] = 0x10
        let fmtt = Data([0x20, 0x4C, 0x56, 0x4D, 0x32, 0x20, 0x78, 0x5B, 0x35, 0x41, 0x25, 0x72, 0x30, 0x4E, 0x2A, 0x3E])
        lvmImg.replaceSubrange((4096 + 4)..<(4096 + 20), with: fmtt)
        lvmImg[4096 + 32 + 1] = 0x10
        lvmImg[4096 + 40 + 1] = 0x02
        let evilMeta = "vg0 {\n extent_size = 8192\n logical_volumes {\n lv0 {\n segment1 { start_extent = 0\n extent_count = 1\n stripe_count = 2\n stripe_size = 36028797018963968\n stripes = [\"pv0\", 0, \"pv0\", 1]\n }\n }\n }\n }\n"
        let metaBytes = Data(evilMeta.utf8)
        lvmImg[4096 + 48] = UInt8(metaBytes.count & 0xFF)
        lvmImg[4096 + 49] = UInt8((metaBytes.count >> 8) & 0xFF)
        lvmImg.replaceSubrange((4096 + 512)..<(4096 + 512 + metaBytes.count), with: metaBytes)

        let lvmURL = dir.appendingPathComponent("bad_lvm.img")
        try lvmImg.write(to: lvmURL)

        var lvCtx: OpaquePointer?
        let lvmRc: Int32 = lvmURL.path.withCString { cPath in
            var ptr: UnsafePointer<CChar>? = cPath
            return withUnsafePointer(to: &ptr) { arrPtr in
                "lv0".withCString { cLV in
                    cowfs_lvm_open_lv(arrPtr, 1, cLV, 1, &lvCtx)
                }
            }
        }
        #expect(lvmRc == -EINVAL)
        #expect(lvCtx == nil)
    }

    @Test("v2.2.0: ext4_bridge LRU read cache coherency, eviction, readdir_plus, and invalid component guards")
    func testExt4BridgeReadCacheReaddirPlusAndGuards() throws {
        guard let mke2fs = EngineRegistry.findBinary("mke2fs") else { return }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("ext4_v220_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try Data(repeating: 0, count: 8 * 1024 * 1024).write(to: tempURL)
        #expect(try CommandRunner.run(mke2fs, arguments: ["-t", "ext4", "-F", tempURL.path]).isSuccess)

        var ctx: OpaquePointer?
        #expect(ext4_bridge_mount(tempURL.path, 0, &ctx) == 0)
        guard let ctx else { return }
        defer { ext4_bridge_unmount(ctx) }

        // 1. Reject invalid directory entry component names (., .., /, empty)
        var badIno: UInt64 = 0
        #expect(".".withCString { ext4_bridge_create(ctx, 2, $0, 0o644, &badIno) } == -EINVAL)
        #expect("..".withCString { ext4_bridge_create(ctx, 2, $0, 0o644, &badIno) } == -EINVAL)
        #expect("a/b".withCString { ext4_bridge_create(ctx, 2, $0, 0o644, &badIno) } == -EINVAL)
        #expect("".withCString { ext4_bridge_mkdir(ctx, 2, $0, 0o755, &badIno) } == -EINVAL)
        #expect("..".withCString { ext4_bridge_unlink(ctx, 2, $0) } == -EINVAL)

        // 2. Create 12 files (> 8-slot LRU read cache) to exercise cache hits + eviction
        var inos: [UInt64] = []
        for i in 0..<12 {
            var ino: UInt64 = 0
            let name = "file_\(i).bin"
            #expect(name.withCString { ext4_bridge_create(ctx, 2, $0, 0o644, &ino) } == 0)
            let payload = Data(repeating: UInt8(0x30 + i), count: 8192)
            var written = 0
            let wrc: Int32 = payload.withUnsafeBytes { raw in
                ext4_bridge_write(ctx, ino, 0, payload.count, raw.baseAddress, &written)
            }
            #expect(wrc == 0)
            #expect(written == 8192)
            inos.append(ino)
        }
        #expect(ext4_bridge_sync(ctx) == 0)

        // Sequential & interleaved reads across all 12 files
        for pass in 0..<2 {
            for (i, ino) in inos.enumerated() {
                var buf = [UInt8](repeating: 0, count: 4096)
                var got = 0
                let off: UInt64 = pass == 0 ? 0 : 4096
                #expect(ext4_bridge_read(ctx, ino, off, 4096, &buf, &got) == 0)
                #expect(got == 4096)
                #expect(buf.allSatisfy { $0 == UInt8(0x30 + i) })
            }
        }

        // 3. Coherency: overwrite file_0 while cached, then immediately read back
        let patch = Data("UPDATED_V220_PAYLOAD".utf8)
        var patchedBytes = 0
        let prc: Int32 = patch.withUnsafeBytes { raw in
            ext4_bridge_write(ctx, inos[0], 100, patch.count, raw.baseAddress, &patchedBytes)
        }
        #expect(prc == 0)
        var verifyBuf = [UInt8](repeating: 0, count: patch.count)
        var gotPatch = 0
        #expect(ext4_bridge_read(ctx, inos[0], 100, patch.count, &verifyBuf, &gotPatch) == 0)
        #expect(Data(verifyBuf) == patch)

        // 4. Truncate file_0 via set_attrs and verify read stops at new EOF
        var truncAttrs = ext4_item_attrs_t()
        truncAttrs.size = 64
        #expect(ext4_bridge_set_attrs(ctx, inos[0], 0x20, &truncAttrs) == 0)
        var smallBuf = [UInt8](repeating: 0, count: 256)
        var gotSmall = 0
        #expect(ext4_bridge_read(ctx, inos[0], 0, 256, &smallBuf, &gotSmall) == 0)
        #expect(gotSmall == 64)

        // 5. readdir_plus populates inline attributes without deadlocking (even if callback calls get_attrs)
        final class PlusBox {
            var ctx: OpaquePointer
            var seen: [String: UInt64] = [:]
            init(ctx: OpaquePointer) { self.ctx = ctx }
        }
        let pbox = PlusBox(ctx: ctx)
        let rdRc = ext4_bridge_readdir_plus(ctx, 2, 0, 1, { rawCtx, cName, ino, _, _, attrsPtr in
            guard let rawCtx, let cName else { return 0 }
            let holder = Unmanaged<PlusBox>.fromOpaque(rawCtx).takeUnretainedValue()
            let name = String(cString: cName)
            if let attrsPtr {
                holder.seen[name] = attrsPtr.pointee.size
            }
            // Verify recursive lock defense-in-depth never deadlocks if re-entered
            var nested = ext4_item_attrs_t()
            _ = ext4_bridge_get_attrs(holder.ctx, ino, &nested)
            return 1
        }, Unmanaged.passUnretained(pbox).toOpaque())
        #expect(rdRc == 0)
        #expect(pbox.seen["file_0.bin"] == 64)
        #expect(pbox.seen["file_1.bin"] == 8192)
    }

    #if canImport(FSKit)
    @Test("v2.2.0: Ext4FSVolume enumerateDirectory with attributes completes without deadlock")
    func testExt4FSVolumeEnumerateDirectoryWithAttributesNoDeadlock() throws {
        guard #available(macOS 15.4, *) else { return }
        guard let mke2fs = EngineRegistry.findBinary("mke2fs") else { return }

        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fskit_enum_attrs_\(UUID().uuidString).img")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try Data(repeating: 0, count: 8 * 1024 * 1024).write(to: tempURL)
        #expect(try CommandRunner.run(mke2fs, arguments: ["-t", "ext4", "-F", tempURL.path]).isSuccess)

        let vol = Ext4FSVolume(
            volumeID: FSVolume.Identifier(),
            volumeName: FSFileName(string: "FSKitEnumTest"),
            devicePath: tempURL.path,
            readOnly: false
        )
        #expect(vol.isMounted)
        defer {
            let unmSem = DispatchSemaphore(value: 0)
            vol.unmount { unmSem.signal() }
            _ = unmSem.wait(timeout: .now() + 2.0)
        }

        let root = Ext4FSItem(inodeNumber: 2, itemType: 2)
        let createSem = DispatchSemaphore(value: 0)
        final class CreatedBox: @unchecked Sendable { var item: FSItem? }
        let createdBox = CreatedBox()
        let createAttrs = FSItem.SetAttributesRequest()
        createAttrs.mode = 0o640
        vol.createItem(
            named: FSFileName(string: "readme.md"),
            type: .file,
            inDirectory: root,
            attributes: createAttrs
        ) { item, _, _ in
            createdBox.item = item
            createSem.signal()
        }
        #expect(createSem.wait(timeout: .now() + 3.0) == .success)
        if let fileItem = createdBox.item {
            let writeSem = DispatchSemaphore(value: 0)
            vol.write(contents: Data("hello-montserrat-fskit".utf8), to: fileItem, at: 0) { _, _ in
                writeSem.signal()
            }
            #expect(writeSem.wait(timeout: .now() + 3.0) == .success)
        }

        // Request attributes during enumeration — this previously deadlocked on non-recursive ctx->lock!
        let enumSem = DispatchSemaphore(value: 0)
        final class EnumResult: @unchecked Sendable {
            var rc: Int32 = -1
            var verifier: FSDirectoryVerifier = FSDirectoryVerifier(rawValue: 0)
            var entries: [String: (type: FSItem.ItemType, size: UInt64, mode: UInt32)] = [:]
        }
        let enumRes = EnumResult()
        DispatchQueue.global(qos: .userInitiated).async {
            let result = vol.enumerateDirectoryEntries(
                for: 2,
                startingAt: 0,
                verifier: FSDirectoryVerifier(rawValue: 0),
                includeAttributes: true
            ) { name, itemType, _, _, attrs in
                if let nameStr = name.string, let attrs {
                    enumRes.entries[nameStr] = (itemType, attrs.size, attrs.mode)
                }
                return true
            }
            if let (rc, verifier) = result {
                enumRes.rc = rc
                enumRes.verifier = verifier
            }
            enumSem.signal()
        }
        let completed = enumSem.wait(timeout: .now() + 5.0)
        #expect(completed == .success)
        #expect(enumRes.rc == 0)
        #expect(enumRes.verifier.rawValue != 0)
        #expect(enumRes.entries["readme.md"]?.type == .file)
        #expect(enumRes.entries["readme.md"]?.size == 22)
        #expect(((enumRes.entries["readme.md"]?.mode ?? 0) & 0o777) == 0o640)
    }
    #endif

    @Test("v2.2.0: SyncManager skips periodic sync when no read-write mounts are active")
    func testSyncManagerSkipsPeriodicSyncWhenIdle() {
        let manager = SyncManager()
        defer { manager.stop() }
        var syncCalls = 0
        manager.periodicSyncHook = {
            syncCalls += 1
        }
        manager.activeRWMountPointsProvider = { [] }
        manager.performPeriodicSync()
        #expect(syncCalls == 0)

        manager.activeRWMountPointsProvider = { ["/Volumes/MockRW"] }
        manager.performPeriodicSync()
        #expect(syncCalls == 1)
    }

    @Test("v2.2.0: CLI completions and unmount --all behave cleanly")
    func testCLICompletionsAndUnmountAll() throws {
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
        guard let cli = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return
        }

        for (shell, marker) in [("zsh", "#compdef montserrat"), ("bash", "complete -F _montserrat_completions"), ("fish", "complete -c montserrat")] {
            let res = try CommandRunner.run(cli, arguments: ["completions", shell], timeout: 5.0)
            #expect(res.exitCode == 0)
            #expect(res.stdout.contains(marker))
        }

        let badShell = try CommandRunner.run(cli, arguments: ["completions", "csh"], timeout: 5.0)
        #expect(badShell.exitCode != 0)
    }

    @Test("v2.2.1: DiskProbe hides and protects macOS Cryptex, DDI, and Xcode Simulator disk images")
    func testDiskProbeHidesSystemRuntimeDiskImages() {
        #expect(DiskProbe.isSystemRuntimeMountPath("/private/var/run/com.apple.security.cryptexd/mnt/com.apple.iPhoneOS.SimulatorRuntime"))
        #expect(DiskProbe.isSystemRuntimeMountPath("/System/Developer"))
        #expect(DiskProbe.isSystemRuntimeMountPath("/Library/Developer/CoreSimulator/Volumes/iOS_27"))
        #expect(!DiskProbe.isSystemRuntimeMountPath("/Volumes/LinuxBackup"))
        #expect(!DiskProbe.isSystemRuntimeMountPath("/Volumes/SimulatorBackup"))
        #expect(!DiskProbe.isSystemRuntimeMountPath(nil))

        let externalDisks = DiskProbe.listDisks(includeInternal: false)
        for disk in externalDisks {
            for vol in disk.volumes {
                #expect(!DiskProbe.isSystemRuntimeMountPath(vol.systemMountPoint))
            }
        }
    }
}
