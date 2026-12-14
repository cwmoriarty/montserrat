import Testing
import Foundation
import CryptoKit
import CExt2FS
import CCowFS
import CLegacyFS
@testable import MontserratCore

@Suite("Real Linux Kernel Disk Image Verification Tests")
struct RealLinuxImageVerificationTests {

    private static let envKey = "MONTSERRAT_LINUX_IMAGES_DIR"
    private static let luksPassphrase = "montserrat-ci-test"

    private func imagesDirectory() -> URL? {
        guard let raw = ProcessInfo.processInfo.environment[Self.envKey], !raw.isEmpty else {
            return nil
        }
        return URL(fileURLWithPath: raw, isDirectory: true)
    }

    private func loadExpectedHashes(from dir: URL) throws -> [String: String] {
        let manifestURL = dir.appendingPathComponent("expected-sha256.txt")
        let text = try String(contentsOf: manifestURL, encoding: .utf8)
        var map: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2 {
                map[String(parts[1])] = String(parts[0]).lowercased()
            }
        }
        return map
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func readExt4File(_ ctx: OpaquePointer, pathComponents: [String]) throws -> Data {
        var curIno: UInt64 = 2 // EXT2_ROOT_INO
        for comp in pathComponents {
            var nextIno: UInt64 = 0
            let rc = comp.withCString { ext4_bridge_lookup(ctx, curIno, $0, &nextIno) }
            #expect(rc == 0, "ext4 lookup failed for '\(comp)' (rc=\(rc))")
            guard rc == 0 else {
                throw MontserratError.commandFailed("ext4_bridge_lookup(\(comp))", exitCode: rc, output: "")
            }
            curIno = nextIno
        }

        var attrs = ext4_item_attrs_t()
        let attrRc = ext4_bridge_get_attrs(ctx, curIno, &attrs)
        #expect(attrRc == 0)
        let totalSize = Int(attrs.size)
        var out = Data()
        out.reserveCapacity(totalSize)
        var offset: UInt64 = 0
        var chunk = [UInt8](repeating: 0, count: 65536)
        while offset < attrs.size {
            let want = min(chunk.count, Int(attrs.size - offset))
            var got: Int = 0
            let rRc = chunk.withUnsafeMutableBytes { raw in
                ext4_bridge_read(ctx, curIno, offset, want, raw.baseAddress, &got)
            }
            #expect(rRc == 0)
            guard rRc == 0, got > 0 else { break }
            out.append(contentsOf: chunk.prefix(got))
            offset += UInt64(got)
        }
        #expect(out.count == totalSize)
        return out
    }

    private func verifyExt4Context(_ ctx: OpaquePointer, expected: [String: String], label: String) throws {
        let small = try readExt4File(ctx, pathComponents: ["small.txt"])
        let comp = try readExt4File(ctx, pathComponents: ["compressible.txt"])
        let stripe = try readExt4File(ctx, pathComponents: ["striped.bin"])
        let nested = try readExt4File(ctx, pathComponents: ["subdir", "nested.txt"])

        #expect(sha256Hex(small) == expected["small.txt"], "[\(label)] small.txt SHA-256 mismatch")
        #expect(sha256Hex(comp) == expected["compressible.txt"], "[\(label)] compressible.txt SHA-256 mismatch")
        #expect(sha256Hex(stripe) == expected["striped.bin"], "[\(label)] striped.bin SHA-256 mismatch")
        #expect(sha256Hex(nested) == expected["subdir/nested.txt"], "[\(label)] subdir/nested.txt SHA-256 mismatch")

        var symIno: UInt64 = 0
        #expect("link.txt".withCString { ext4_bridge_lookup(ctx, 2, $0, &symIno) } == 0)
        var linkBuf = [CChar](repeating: 0, count: 256)
        var linkLen: Int = 0
        #expect(ext4_bridge_readlink(ctx, symIno, &linkBuf, linkBuf.count, &linkLen) == 0)
        let target = linkBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        #expect(target == "small.txt", "[\(label)] symlink mismatch: got '\(target)'")
    }

    private func readCowFSFile(_ fs: OpaquePointer, path: String) throws -> Data {
        var ino: UInt64 = 0
        let lRc = path.withCString { cowfs_lookup_path(fs, $0, &ino) }
        #expect(lRc == 0, "cowfs_lookup_path(\(path)) failed with \(lRc)")
        guard lRc == 0 else {
            throw MontserratError.commandFailed("cowfs_lookup_path(\(path))", exitCode: lRc, output: "")
        }

        var attrs = cowfs_item_attrs_t()
        let gRc = cowfs_getattr(fs, ino, &attrs)
        #expect(gRc == 0)
        let totalSize = Int(attrs.size)
        var out = Data()
        out.reserveCapacity(totalSize)
        var offset: UInt64 = 0
        var chunk = [UInt8](repeating: 0, count: 65536)
        while offset < attrs.size {
            let want = min(chunk.count, Int(attrs.size - offset))
            var got: Int = 0
            let rRc = chunk.withUnsafeMutableBytes { raw in
                cowfs_read(fs, ino, offset, want, raw.baseAddress, &got)
            }
            #expect(rRc == 0)
            guard rRc == 0, got > 0 else { break }
            out.append(contentsOf: chunk.prefix(got))
            offset += UInt64(got)
        }
        #expect(out.count == totalSize)
        return out
    }

    private func readLegacyFSFile(_ fs: OpaquePointer, path: String) throws -> Data {
        var ino: UInt64 = 0
        let lRc = path.withCString { legacyfs_lookup_path(fs, $0, &ino) }
        #expect(lRc == 0, "legacyfs_lookup_path(\(path)) failed with \(lRc)")
        guard lRc == 0 else {
            throw MontserratError.commandFailed("legacyfs_lookup_path(\(path))", exitCode: lRc, output: "")
        }

        var attrs = legacyfs_attr_t()
        let gRc = legacyfs_getattr(fs, ino, &attrs)
        #expect(gRc == 0)
        let totalSize = Int(attrs.size)
        var out = Data()
        out.reserveCapacity(totalSize)
        var offset: UInt64 = 0
        var chunk = [UInt8](repeating: 0, count: 65536)
        while offset < attrs.size {
            let want = min(chunk.count, Int(attrs.size - offset))
            var got: Int = 0
            let rRc = chunk.withUnsafeMutableBytes { raw in
                legacyfs_read(fs, ino, offset, want, raw.baseAddress, &got)
            }
            #expect(rRc == 0)
            guard rRc == 0, got > 0 else { break }
            out.append(contentsOf: chunk.prefix(got))
            offset += UInt64(got)
        }
        #expect(out.count == totalSize)
        return out
    }

    private func verifyLUKS2InnerExt4(imageURL: URL, expected: [String: String], label: String) throws {
        var info = cowfs_luks_info_t()
        let probeRc = imageURL.path.withCString { cowfs_luks_probe($0, &info) }
        #expect(probeRc == 0, "[\(label)] cowfs_luks_probe failed with \(probeRc)")
        #expect(info.version == 2)
        #expect(info.active_slots >= 1)

        var luksCtx: OpaquePointer?
        let unlockRc = imageURL.path.withCString { cPath in
            Self.luksPassphrase.withCString { cPass in
                cowfs_luks_unlock(cPath, cPass, 1, &luksCtx)
            }
        }
        #expect(unlockRc == 0, "[\(label)] cowfs_luks_unlock failed with \(unlockRc)")
        guard unlockRc == 0, let luks = luksCtx else { return }
        defer { cowfs_luks_close(luks) }

        // Verify decrypted inner superblock is ext4 via SuperblockProbe
        struct LuksSuperblockReader: SuperblockReadable {
            let ctx: OpaquePointer
            func readBytes(offset: UInt64, length: Int) -> Data? {
                var buf = Data(count: length)
                let rc = buf.withUnsafeMutableBytes { raw in
                    cowfs_luks_pread(ctx, offset, length, raw.baseAddress)
                }
                return rc == 0 ? buf : nil
            }
        }
        let innerProbe = SuperblockProbe.probe(reader: LuksSuperblockReader(ctx: luks))
        #expect(innerProbe?.fileSystem == .ext4, "[\(label)] inner decrypted filesystem must be ext4")

        // Mount decrypted LUKS payload directly via ext4_bridge_mount_io callback bridge
        final class LuksIOBox {
            let ctx: OpaquePointer
            let payloadSize: UInt64
            init(ctx: OpaquePointer) {
                self.ctx = ctx
                self.payloadSize = cowfs_luks_size(ctx)
            }
        }
        let box = LuksIOBox(ctx: luks)
        let boxPtr = Unmanaged.passUnretained(box).toOpaque()

        let readFn: ext4_io_read_fn = { rawCtx, offset, length, buffer, outRead in
            guard let rawCtx, let buffer else { return Int32(-EINVAL) }
            let b = Unmanaged<LuksIOBox>.fromOpaque(rawCtx).takeUnretainedValue()
            if offset >= b.payloadSize {
                outRead?.pointee = 0
                return 0
            }
            let avail = min(UInt64(length), b.payloadSize - offset)
            let rc = cowfs_luks_pread(b.ctx, offset, Int(avail), buffer)
            if rc != 0 { return rc }
            outRead?.pointee = Int(avail)
            return 0
        }

        var extCtx: OpaquePointer?
        let mRc = label.withCString { cName in
            ext4_bridge_mount_io(cName, 1, 512, boxPtr, readFn, nil, nil, &extCtx)
        }
        #expect(mRc == 0, "[\(label)] ext4_bridge_mount_io on decrypted LUKS payload failed with \(mRc)")
        guard mRc == 0, let validExt = extCtx else { return }
        defer { ext4_bridge_unmount(validExt) }

        try verifyExt4Context(validExt, expected: expected, label: label)
    }

    @Test("Verify SuperblockProbe, CExt2FS, CCowFS, CLegacyFS, and LUKS2 (PBKDF2 & Argon2id) on real Linux kernel images")
    func testRealLinuxKernelImagesEndToEnd() throws {
        guard let dir = imagesDirectory() else {
            // Gracefully skip locally when MONTSERRAT_LINUX_IMAGES_DIR is not set;
            // GitHub Actions CI always sets MONTSERRAT_LINUX_IMAGES_DIR and enforces every check.
            return
        }

        let expected = try loadExpectedHashes(from: dir)
        #expect(expected.count >= 4)

        let ext4URL = dir.appendingPathComponent("ext4.img")
        let xfsURL = dir.appendingPathComponent("xfs.img")
        let btrfsZstdURL = dir.appendingPathComponent("btrfs-zstd.img")
        let btrfsR5D1 = dir.appendingPathComponent("btrfs-raid5-d1.img")
        let btrfsR5D2 = dir.appendingPathComponent("btrfs-raid5-d2.img")
        let btrfsR5D3 = dir.appendingPathComponent("btrfs-raid5-d3.img")
        let ntfsURL = dir.appendingPathComponent("ntfs.img")
        let luksPbkdf2URL = dir.appendingPathComponent("luks2-pbkdf2.img")
        let luksArgon2URL = dir.appendingPathComponent("luks2-argon2id.img")

        // 1. SuperblockProbe detection on all real Linux images
        let pExt4 = SuperblockProbe.probe(path: ext4URL.path)
        #expect(pExt4?.fileSystem == .ext4)
        #expect(pExt4?.label == "EXT4_CI")

        let pXfs = SuperblockProbe.probe(path: xfsURL.path)
        #expect(pXfs?.fileSystem == .xfs)
        #expect(pXfs?.label == "XFS_CI")

        let pBtrfs = SuperblockProbe.probe(path: btrfsZstdURL.path)
        #expect(pBtrfs?.fileSystem == .btrfs)
        #expect(pBtrfs?.label == "BTRFS_ZSTD")

        let pNtfs = SuperblockProbe.probe(path: ntfsURL.path)
        #expect(pNtfs?.fileSystem == .ntfs)

        let pLuksP = SuperblockProbe.probe(path: luksPbkdf2URL.path)
        #expect(pLuksP?.fileSystem == .luks2)

        let pLuksA = SuperblockProbe.probe(path: luksArgon2URL.path)
        #expect(pLuksA?.fileSystem == .luks2)

        // 2. CExt2FS read verification on real Linux ext4.img
        var extCtx: OpaquePointer?
        #expect(ext4_bridge_mount(ext4URL.path, 1, &extCtx) == 0)
        if let extCtx {
            defer { ext4_bridge_unmount(extCtx) }
            try verifyExt4Context(extCtx, expected: expected, label: "CExt2FS ext4.img")
        }

        // 3. CCowFS XFS read verification on real Linux xfs.img
        var xfsCtx: OpaquePointer?
        #expect(xfsURL.path.withCString { cowfs_mount_path(COWFS_KIND_XFS, $0, 1, &xfsCtx) } == 0)
        if let xfsCtx {
            defer { cowfs_unmount(xfsCtx) }
            #expect(sha256Hex(try readCowFSFile(xfsCtx, path: "/small.txt")) == expected["small.txt"])
            #expect(sha256Hex(try readCowFSFile(xfsCtx, path: "/compressible.txt")) == expected["compressible.txt"])
            #expect(sha256Hex(try readCowFSFile(xfsCtx, path: "/striped.bin")) == expected["striped.bin"])
            #expect(sha256Hex(try readCowFSFile(xfsCtx, path: "/subdir/nested.txt")) == expected["subdir/nested.txt"])
        }

        // 4. CCowFS Btrfs mount & tree lookup on real Linux btrfs-zstd.img
        var btrfsCtx: OpaquePointer?
        #expect(btrfsZstdURL.path.withCString { cowfs_mount_path(COWFS_KIND_BTRFS, $0, 1, &btrfsCtx) } == 0)
        if let btrfsCtx {
            defer { cowfs_unmount(btrfsCtx) }
            var foundIno: UInt64 = 0
            #expect("/subdir/nested.txt".withCString { cowfs_lookup_path(btrfsCtx, $0, &foundIno) } == 0)
            #expect(foundIno > 0)
        }

        // 5. CLegacyFS verification on real Linux Btrfs Zstd + 3-disk RAID5 (healthy + degraded missing disk 2)
        var lfsZstd: OpaquePointer?
        #expect(btrfsZstdURL.path.withCString { legacyfs_open_path($0, LEGACYFS_KIND_BTRFS, &lfsZstd) } == 0)
        if let lfsZstd {
            defer { legacyfs_close(lfsZstd) }
            #expect(sha256Hex(try readLegacyFSFile(lfsZstd, path: "/small.txt")) == expected["small.txt"])
            #expect(sha256Hex(try readLegacyFSFile(lfsZstd, path: "/compressible.txt")) == expected["compressible.txt"])
            #expect(sha256Hex(try readLegacyFSFile(lfsZstd, path: "/striped.bin")) == expected["striped.bin"])
            #expect(sha256Hex(try readLegacyFSFile(lfsZstd, path: "/subdir/nested.txt")) == expected["subdir/nested.txt"])
        }

        func verifyLegacyMultiBtrfs(_ urls: [URL], label: String) throws {
            let cStrings = urls.map { strdup($0.path) }
            defer { for p in cStrings { free(p) } }
            let constPtrs: [UnsafePointer<CChar>?] = cStrings.map { UnsafePointer($0) }
            var lfs: OpaquePointer?
            let rc = constPtrs.withUnsafeBufferPointer { buf in
                legacyfs_open_paths(buf.baseAddress, buf.count, LEGACYFS_KIND_BTRFS, &lfs)
            }
            #expect(rc == 0, "[\(label)] legacyfs_open_paths failed with \(rc)")
            guard rc == 0, let lfs else { return }
            defer { legacyfs_close(lfs) }

            #expect(sha256Hex(try readLegacyFSFile(lfs, path: "/small.txt")) == expected["small.txt"], "[\(label)] small.txt mismatch")
            #expect(sha256Hex(try readLegacyFSFile(lfs, path: "/compressible.txt")) == expected["compressible.txt"], "[\(label)] compressible.txt mismatch")
            #expect(sha256Hex(try readLegacyFSFile(lfs, path: "/striped.bin")) == expected["striped.bin"], "[\(label)] striped.bin mismatch")
            #expect(sha256Hex(try readLegacyFSFile(lfs, path: "/subdir/nested.txt")) == expected["subdir/nested.txt"], "[\(label)] subdir/nested.txt mismatch")
        }

        try verifyLegacyMultiBtrfs([btrfsR5D1, btrfsR5D2, btrfsR5D3], label: "CLegacyFS Btrfs RAID5 healthy")
        try verifyLegacyMultiBtrfs([btrfsR5D1, btrfsR5D3], label: "CLegacyFS Btrfs RAID5 degraded (missing disk 2)")

        // 6. CCowFS LUKS2 unlock & decrypted inner ext4 byte-for-byte SHA-256 verification (PBKDF2 + Argon2id)
        try verifyLUKS2InnerExt4(imageURL: luksPbkdf2URL, expected: expected, label: "LUKS2 PBKDF2")
        try verifyLUKS2InnerExt4(imageURL: luksArgon2URL, expected: expected, label: "LUKS2 Argon2id")
    }
}
