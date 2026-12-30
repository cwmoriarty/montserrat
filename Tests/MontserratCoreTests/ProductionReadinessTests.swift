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
}
