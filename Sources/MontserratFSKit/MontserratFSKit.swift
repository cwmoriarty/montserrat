import Foundation
import MontserratCore
import CExt2FS
import CLegacyFS
import CAppleExplorer
import CCowFS

public enum FSKitSupport {
    public static var isSupportedOnCurrentOS: Bool {
        #if canImport(FSKit)
        if #available(macOS 15.4, *) {
            return true
        }
        #endif
        return false
    }

    public static func checkAvailability() -> (available: Bool, reason: String) {
        #if canImport(FSKit)
        guard isSupportedOnCurrentOS else {
            return (false, "FSKit requires macOS 15.4 or later.")
        }
        return (true, "FSKit native user-space filesystem framework is available.")
        #else
        return (false, "FSKit requires macOS 15.4 or later (FSKit SDK unavailable at build time).")
        #endif
    }
}

/// Montserrat FSKit Provider coordinating native Apple FSKit vs FUSE-T shims
public final class MontserratFSKitManager: Sendable {
    public static let shared = MontserratFSKitManager()

    public init() {}

    /// Evaluates the preferred mounting engine: Native FSKit or FUSE-T fallback
    public func preferredEngine(for target: String) -> EngineType {
        let availability = FSKitSupport.checkAvailability()
        if availability.available {
            return .fskit
        }
        return .fuseT
    }

    public enum EngineType: String, Sendable {
        case fskit = "Apple FSKit (Native VFS)"
        case fuseT = "FUSE-T (User-space Loopback)"
    }
}

#if canImport(FSKit)
import FSKit

/// Ext4 FSItem holding ext4 inode identity
@available(macOS 15.4, *)
public final class Ext4FSItem: FSItem, @unchecked Sendable {
    public let inodeNumber: UInt64
    public let itemType: UInt8

    public init(inodeNumber: UInt64, itemType: UInt8 = 0) {
        self.inodeNumber = inodeNumber
        self.itemType = itemType
        super.init()
    }
}

@available(macOS 15.4, *)
private final class FSBlockDeviceIOBridge: SuperblockReadable, @unchecked Sendable {
    let resource: FSBlockDeviceResource
    private let cacheLock = NSLock()
    private let blockSize: Int
    private let slotCount = 32

    private final class CacheSlot {
        var blockIndex: UInt64 = UInt64.max
        var validLength: Int = 0
        var lastUsed: UInt64 = 0
        var data: [UInt8]
        init(size: Int) {
            self.data = [UInt8](repeating: 0, count: size)
        }
    }

    private var slots: [CacheSlot]
    private var accessCounter: UInt64 = 0
    private var writeGeneration: UInt64 = 0

    init(resource: FSBlockDeviceResource) {
        self.resource = resource
        let pbs = max(Int(resource.physicalBlockSize), 512)
        // Align cache slot size to a multiple of physicalBlockSize, at least 16 KiB
        let minSlot = 16384
        self.blockSize = ((minSlot + pbs - 1) / pbs) * pbs
        self.slots = (0..<32).map { _ in CacheSlot(size: ((minSlot + pbs - 1) / pbs) * pbs) }
    }

    func invalidateCache() {
        cacheLock.lock()
        writeGeneration &+= 1
        for slot in slots {
            slot.blockIndex = UInt64.max
            slot.validLength = 0
        }
        cacheLock.unlock()
    }

    private func invalidateRange(offset: UInt64, length: Int) {
        guard length > 0 else { return }
        let bs = UInt64(blockSize)
        let firstBlock = offset / bs
        let lastByte = offset &+ UInt64(length - 1)
        let lastBlock = lastByte / bs
        cacheLock.lock()
        writeGeneration &+= 1
        for slot in slots {
            if slot.blockIndex != UInt64.max && slot.blockIndex >= firstBlock && slot.blockIndex <= lastBlock {
                slot.blockIndex = UInt64.max
                slot.validLength = 0
            }
        }
        cacheLock.unlock()
    }

    /// Reads directly into `destination` without intermediate Data allocations.
    /// Returns the number of bytes read, or -1 on error.
    func readInto(offset: UInt64, length: Int, destination: UnsafeMutableRawPointer) -> Int {
        guard length >= 0 else { return -1 }
        if length == 0 { return 0 }
        guard offset <= UInt64(Int.max),
              UInt64(length) <= UInt64(Int.max) - offset else {
            return -1
        }

        let pbs = max(Int(resource.physicalBlockSize), 512)
        let uPbs = UInt64(pbs)

        // Large aligned reads bypass the cache and read directly into destination (zero extra copies).
        if length > blockSize * 4,
           (offset % uPbs) == 0,
           (length % pbs) == 0 {
            let rawBuf = UnsafeMutableRawBufferPointer(start: destination, count: length)
            do {
                return try resource.read(into: rawBuf, startingAt: off_t(offset), length: length)
            } catch {
                return -1
            }
        }

        // Large unaligned reads bypass cache and do a single aligned read + memcpy.
        if length > blockSize * 4 {
            let alignedStart = (offset / uPbs) * uPbs
            let end = offset + UInt64(length)
            let alignedEnd = ((end + uPbs - 1) / uPbs) * uPbs
            guard alignedEnd >= alignedStart,
                  alignedEnd <= UInt64(Int.max),
                  (alignedEnd - alignedStart) <= UInt64(Int.max) else {
                return -1
            }
            let alignedLength = Int(alignedEnd - alignedStart)
            var buf = [UInt8](repeating: 0, count: alignedLength)
            do {
                let got = try buf.withUnsafeMutableBytes { rawBuf in
                    try resource.read(into: rawBuf, startingAt: off_t(alignedStart), length: alignedLength)
                }
                let innerOff = Int(offset - alignedStart)
                guard got > innerOff else { return -1 }
                let available = min(length, got - innerOff)
                buf.withUnsafeBytes { rawBuf in
                    if let src = rawBuf.baseAddress {
                        memcpy(destination, src.advanced(by: innerOff), available)
                    }
                }
                return available
            } catch {
                return -1
            }
        }

        // Cached block read path (metadata, directory walks, small/medium reads).
        let bs = UInt64(blockSize)
        var remaining = length
        var curOff = offset
        var dstOff = 0

        while remaining > 0 {
            let blkIdx = curOff / bs
            let inBlkOff = Int(curOff % bs)
            let chunk = min(remaining, blockSize - inBlkOff)

            cacheLock.lock()
            let genAtStart = writeGeneration
            accessCounter &+= 1
            let stamp = accessCounter

            var hitSlot: CacheSlot?
            for slot in slots where slot.blockIndex == blkIdx {
                slot.lastUsed = stamp
                hitSlot = slot
                break
            }

            if let hit = hitSlot {
                if hit.validLength <= inBlkOff {
                    cacheLock.unlock()
                    return dstOff > 0 ? dstOff : -1
                }
                let avail = min(chunk, hit.validLength - inBlkOff)
                hit.data.withUnsafeBytes { rawBuf in
                    if let src = rawBuf.baseAddress {
                        memcpy(destination.advanced(by: dstOff), src.advanced(by: inBlkOff), avail)
                    }
                }
                cacheLock.unlock()
                dstOff += avail
                curOff += UInt64(avail)
                remaining -= avail
                if avail < chunk { break }
                continue
            }
            cacheLock.unlock()

            // Cache miss: read block outside lock to avoid stalling concurrent hits on other blocks.
            let blkStart = blkIdx * bs
            guard blkStart <= UInt64(Int.max) else { return dstOff > 0 ? dstOff : -1 }
            var tmp = [UInt8](repeating: 0, count: blockSize)
            let got: Int
            do {
                got = try tmp.withUnsafeMutableBytes { rawBuf in
                    try resource.read(into: rawBuf, startingAt: off_t(blkStart), length: blockSize)
                }
            } catch {
                // Near end-of-device, retry with exact pbs-aligned read up to end of requested range.
                let alignedStart = (curOff / uPbs) * uPbs
                let end = curOff + UInt64(chunk)
                let alignedEnd = ((end + uPbs - 1) / uPbs) * uPbs
                guard alignedEnd >= alignedStart, alignedEnd <= UInt64(Int.max) else {
                    return dstOff > 0 ? dstOff : -1
                }
                let alignedLength = Int(alignedEnd - alignedStart)
                var tailBuf = [UInt8](repeating: 0, count: alignedLength)
                do {
                    let tailGot = try tailBuf.withUnsafeMutableBytes { rawBuf in
                        try resource.read(into: rawBuf, startingAt: off_t(alignedStart), length: alignedLength)
                    }
                    let innerOff = Int(curOff - alignedStart)
                    guard tailGot > innerOff else { return dstOff > 0 ? dstOff : -1 }
                    let avail = min(chunk, tailGot - innerOff)
                    tailBuf.withUnsafeBytes { rawBuf in
                        if let src = rawBuf.baseAddress {
                            memcpy(destination.advanced(by: dstOff), src.advanced(by: innerOff), avail)
                        }
                    }
                    dstOff += avail
                    curOff += UInt64(avail)
                    remaining -= avail
                    if avail < chunk { break }
                    continue
                } catch {
                    return dstOff > 0 ? dstOff : -1
                }
            }

            if got <= inBlkOff {
                return dstOff > 0 ? dstOff : -1
            }
            let avail = min(chunk, got - inBlkOff)
            tmp.withUnsafeBytes { rawBuf in
                if let src = rawBuf.baseAddress {
                    memcpy(destination.advanced(by: dstOff), src.advanced(by: inBlkOff), avail)
                }
            }

            cacheLock.lock()
            if writeGeneration == genAtStart {
                accessCounter &+= 1
                let storeStamp = accessCounter
                var victim = slots[0]
                for slot in slots {
                    if slot.blockIndex == blkIdx {
                        victim = slot
                        break
                    }
                    if slot.blockIndex == UInt64.max || slot.lastUsed < victim.lastUsed {
                        victim = slot
                    }
                }
                victim.blockIndex = blkIdx
                victim.validLength = got
                victim.lastUsed = storeStamp
                victim.data = tmp
            }
            cacheLock.unlock()

            dstOff += avail
            curOff += UInt64(avail)
            remaining -= avail
            if avail < chunk { break }
        }

        return dstOff
    }

    func readBytes(offset: UInt64, length: Int) -> Data? {
        guard length >= 0 else { return nil }
        if length == 0 { return Data() }
        var data = Data(count: length)
        let got = data.withUnsafeMutableBytes { rawBuf -> Int in
            guard let base = rawBuf.baseAddress else { return -1 }
            return readInto(offset: offset, length: length, destination: base)
        }
        guard got >= 0 else { return nil }
        if got < length {
            data.count = got
        }
        return data
    }

    func writeBytes(offset: UInt64, buffer: UnsafeRawPointer, length: Int) -> Int32 {
        guard length >= 0 else { return Int32(-EINVAL) }
        if length == 0 { return 0 }
        guard offset <= UInt64(Int.max),
              UInt64(length) <= UInt64(Int.max) - offset else {
            return Int32(-EINVAL)
        }

        invalidateRange(offset: offset, length: length)

        let pbs = max(Int(resource.physicalBlockSize), 512)
        let uPbs = UInt64(pbs)
        let alignedStart = (offset / uPbs) * uPbs
        let end = offset + UInt64(length)
        let alignedEnd = ((end + uPbs - 1) / uPbs) * uPbs
        guard alignedEnd >= alignedStart,
              alignedEnd <= UInt64(Int.max),
              (alignedEnd - alignedStart) <= UInt64(Int.max) else {
            return Int32(-EINVAL)
        }
        let alignedLength = Int(alignedEnd - alignedStart)

        if alignedStart == offset && alignedLength == length {
            let rawBuf = UnsafeRawBufferPointer(start: buffer, count: length)
            do {
                let put = try resource.write(from: rawBuf, startingAt: off_t(alignedStart), length: length)
                return put == length ? 0 : Int32(-EIO)
            } catch {
                return Int32(-EIO)
            }
        }

        var tmp = [UInt8](repeating: 0, count: alignedLength)
        do {
            _ = try tmp.withUnsafeMutableBytes { rawBuf in
                try resource.read(into: rawBuf, startingAt: off_t(alignedStart), length: alignedLength)
            }
            let innerOff = Int(offset - alignedStart)
            tmp.withUnsafeMutableBytes { rawBuf in
                if let dst = rawBuf.baseAddress {
                    memcpy(dst.advanced(by: innerOff), buffer, length)
                }
            }
            let put = try tmp.withUnsafeBytes { rawBuf in
                try resource.write(from: rawBuf, startingAt: off_t(alignedStart), length: alignedLength)
            }
            return put == alignedLength ? 0 : Int32(-EIO)
        } catch {
            return Int32(-EIO)
        }
    }
}

/// Serializes C handle operations and drains in-flight XPC calls safely before unmount/deinit.
@available(macOS 15.4, *)
private final class VolumeHandleGate: @unchecked Sendable {
    private let lock = NSRecursiveLock()
    private var handle: OpaquePointer?
    private var ioBridge: FSBlockDeviceIOBridge?
    private var isUnmounted: Bool = false

    var isMounted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !isUnmounted && handle != nil
    }

    func setHandle(_ newHandle: OpaquePointer?, ioBridge newBridge: FSBlockDeviceIOBridge?) {
        lock.lock()
        defer { lock.unlock() }
        self.ioBridge = newBridge
        self.handle = newHandle
        self.isUnmounted = (newHandle == nil)
    }

    func withHandle<T>(_ body: (OpaquePointer) -> T) -> T? {
        lock.lock()
        defer { lock.unlock() }
        guard !isUnmounted, let h = handle else { return nil }
        return body(h)
    }

    func mountIfNeeded(_ open: () -> (OpaquePointer, FSBlockDeviceIOBridge?)?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if !isUnmounted, handle != nil {
            return true
        }
        guard let opened = open() else { return false }
        self.ioBridge = opened.1
        self.handle = opened.0
        self.isUnmounted = false
        return true
    }

    func unmount(close: (OpaquePointer) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        isUnmounted = true
        if let h = handle {
            handle = nil
            // Keep ioBridge alive until C close/unmount finishes flushing!
            close(h)
        }
        ioBridge?.invalidateCache()
        ioBridge = nil
    }
}

/// Ext4 Native FSKit Volume implementation
@available(macOS 15.4, *)
public final class Ext4FSVolume: FSVolume, FSVolume.Operations, FSVolume.ReadWriteOperations, @unchecked Sendable {
    private let gate = VolumeHandleGate()
    public let blockResource: FSBlockDeviceResource?
    public let rawDevicePath: String
    public let isReadOnly: Bool
    public var isMounted: Bool { gate.isMounted }

    public init(volumeID: FSVolume.Identifier, volumeName: FSFileName, devicePath: String, readOnly: Bool = false) {
        self.blockResource = nil
        self.rawDevicePath = devicePath
        self.isReadOnly = readOnly
        super.init(volumeID: volumeID, volumeName: volumeName)

        var ctx: OpaquePointer?
        let rc = ext4_bridge_mount(devicePath, readOnly ? 1 : 0, &ctx)
        if rc == 0, let ctx {
            gate.setHandle(ctx, ioBridge: nil)
        }
    }

    public init(volumeID: FSVolume.Identifier, volumeName: FSFileName, resource: FSBlockDeviceResource, readOnly: Bool = false) {
        self.blockResource = resource
        self.rawDevicePath = "/dev/\(resource.bsdName)"
        self.isReadOnly = readOnly || !resource.isWritable
        super.init(volumeID: volumeID, volumeName: volumeName)
        _ = gate.mountIfNeeded { [self] in openViaResource(resource) }
    }

    private func openViaResource(_ resource: FSBlockDeviceResource) -> (OpaquePointer, FSBlockDeviceIOBridge?)? {
        let bridge = FSBlockDeviceIOBridge(resource: resource)
        let ctxPtr = Unmanaged.passUnretained(bridge).toOpaque()
        let pbs = UInt32(max(resource.physicalBlockSize, 512))

        let readFn: ext4_io_read_fn = { rawCtx, offset, length, buffer, outRead in
            guard let rawCtx, let buffer else { return Int32(-EINVAL) }
            guard offset <= UInt64(Int.max), UInt64(length) <= UInt64(Int.max) - offset else {
                return Int32(-EINVAL)
            }
            let box = Unmanaged<FSBlockDeviceIOBridge>.fromOpaque(rawCtx).takeUnretainedValue()
            let got = box.readInto(offset: offset, length: length, destination: buffer)
            guard got >= 0 else { return Int32(-EIO) }
            outRead?.pointee = got
            return 0
        }

        let writeFn: ext4_io_write_fn = { rawCtx, offset, length, buffer, outWritten in
            guard let rawCtx, let buffer else { return Int32(-EINVAL) }
            guard offset <= UInt64(Int.max), UInt64(length) <= UInt64(Int.max) - offset else {
                return Int32(-EINVAL)
            }
            let box = Unmanaged<FSBlockDeviceIOBridge>.fromOpaque(rawCtx).takeUnretainedValue()
            let rc = box.writeBytes(offset: offset, buffer: buffer, length: length)
            if rc == 0 {
                outWritten?.pointee = length
                return 0
            }
            return rc
        }

        let flushFn: ext4_io_flush_fn = { rawCtx in
            guard let rawCtx else { return 0 }
            let box = Unmanaged<FSBlockDeviceIOBridge>.fromOpaque(rawCtx).takeUnretainedValue()
            do {
                try box.resource.metadataFlush()
                return 0
            } catch {
                return Int32(-EIO)
            }
        }

        var ctx: OpaquePointer?
        let rc = resource.bsdName.withCString { cName in
            ext4_bridge_mount_io(
                cName,
                isReadOnly ? 1 : 0,
                pbs,
                ctxPtr,
                readFn,
                isReadOnly ? nil : writeFn,
                flushFn,
                &ctx
            )
        }
        guard rc == 0, let ctx else { return nil }
        return (ctx, bridge)
    }

    deinit {
        gate.unmount { ext4_bridge_unmount($0) }
    }

    // MARK: - FSVolumeCommonOperations
    public var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let caps = FSVolume.SupportedCapabilities()
        caps.supportsPersistentObjectIDs = true
        caps.supportsSymbolicLinks = true
        caps.supportsHardLinks = true
        caps.supportsJournal = true
        caps.supportsActiveJournal = true
        return caps
    }

    public var volumeStatistics: FSStatFSResult {
        let stat = FSStatFSResult(fileSystemTypeName: "ext4")
        let result: (UInt64, UInt64, UInt32)? = gate.withHandle { ctx in
            var totalBytes: UInt64 = 0
            var freeBytes: UInt64 = 0
            var bsize: UInt32 = 4096
            _ = ext4_bridge_statfs(ctx, &totalBytes, &freeBytes, &bsize)
            return (totalBytes, freeBytes, bsize)
        }
        guard let (totalBytes, freeBytes, bsize) = result else {
            stat.blockSize = 4096
            stat.ioSize = 65536
            return stat
        }

        stat.blockSize = Int(bsize)
        stat.ioSize = Int(bsize * 16)
        stat.totalBytes = totalBytes
        stat.freeBytes = freeBytes
        stat.availableBytes = freeBytes
        if bsize > 0 {
            stat.totalBlocks = totalBytes / UInt64(bsize)
            stat.freeBlocks = freeBytes / UInt64(bsize)
            stat.availableBlocks = freeBytes / UInt64(bsize)
        }
        return stat
    }

    public func mount(options: FSTaskOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        let ok = gate.mountIfNeeded { [self] in
            if let resource = blockResource {
                return openViaResource(resource)
            }
            var ctx: OpaquePointer?
            let rc = ext4_bridge_mount(rawDevicePath, isReadOnly ? 1 : 0, &ctx)
            guard rc == 0, let ctx else { return nil }
            return (ctx, nil)
        }
        if ok {
            reply(nil)
        } else {
            reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "Failed to mount ext4 volume"]))
        }
    }

    public func unmount(replyHandler reply: @escaping @Sendable () -> Void) {
        gate.unmount { ext4_bridge_unmount($0) }
        reply()
    }

    public func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        let rc: Int32 = gate.withHandle { ext4_bridge_sync($0) } ?? 0
        if rc == 0 {
            reply(nil)
        } else {
            reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
        }
    }

    public func reclaimItem(_ item: FSItem, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    // MARK: - FSVolumePathConfOperations
    public var maximumLinkCount: Int { 65000 }
    public var maximumNameLength: Int { 255 }
    public var restrictsOwnershipChanges: Bool { true }
    public var truncatesLongNames: Bool { false }

    // MARK: - FSVolumeOperations
    public func activate(options: FSTaskOptions, replyHandler reply: @escaping @Sendable (FSItem?, (any Error)?) -> Void) {
        let rootItem = Ext4FSItem(inodeNumber: 2, itemType: 2) // EXT2_ROOT_INO = 2
        reply(rootItem, nil)
    }

    public func deactivate(options: FSDeactivateOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    public func lookupItem(named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard let nameStr = name.string, !nameStr.isEmpty else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirIno = (directory as? Ext4FSItem)?.inodeNumber ?? 2
        let res: (Int32, UInt64)? = gate.withHandle { ctx in
            var foundIno: UInt64 = 0
            let rc = nameStr.withCString { cName in
                ext4_bridge_lookup(ctx, dirIno, cName, &foundIno)
            }
            return (rc, foundIno)
        }
        guard let (rc, foundIno) = res else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }

        if rc == 0 {
            let childItem = Ext4FSItem(inodeNumber: foundIno)
            reply(childItem, name, nil)
        } else if rc == -ENOENT {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)))
        } else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
        }
    }

    public func createItem(
        named name: FSFileName,
        type: FSItem.ItemType,
        inDirectory directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard let nameStr = name.string else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirIno = (directory as? Ext4FSItem)?.inodeNumber ?? 2
        let isDir = (type == .directory)
        let mode = newAttributes.isValid(.mode) ? newAttributes.mode : (isDir ? 0o755 : 0o644)

        let res: (Int32, UInt64)? = gate.withHandle { ctx in
            var outIno: UInt64 = 0
            let rc = nameStr.withCString { cName in
                isDir ? ext4_bridge_mkdir(ctx, dirIno, cName, mode, &outIno)
                      : ext4_bridge_create(ctx, dirIno, cName, mode, &outIno)
            }
            return (rc, outIno)
        }
        guard let (rc, outIno) = res else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }

        if rc == 0 {
            let item = Ext4FSItem(inodeNumber: outIno, itemType: isDir ? 2 : 1)
            reply(item, name, nil)
        } else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func createSymbolicLink(
        named name: FSFileName,
        inDirectory directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        linkContents contents: FSFileName,
        replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        let dirIno = (directory as? Ext4FSItem)?.inodeNumber ?? 2
        guard let nameStr = name.string, !nameStr.isEmpty, let targetStr = contents.string else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }

        let res: (Int32, UInt64)? = gate.withHandle { ctx in
            var outIno: UInt64 = 0
            let rc = nameStr.withCString { cName in
                targetStr.withCString { cTarget in
                    ext4_bridge_symlink(ctx, dirIno, cName, cTarget, &outIno)
                }
            }
            return (rc, outIno)
        }
        guard let (rc, outIno) = res else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }

        if rc == 0 {
            let item = Ext4FSItem(inodeNumber: outIno, itemType: 3)
            reply(item, name, nil)
        } else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func createLink(
        to item: FSItem,
        named name: FSFileName,
        inDirectory directory: FSItem,
        replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard let targetIno = (item as? Ext4FSItem)?.inodeNumber,
              let nameStr = name.string, !nameStr.isEmpty else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirIno = (directory as? Ext4FSItem)?.inodeNumber ?? 2

        guard let rc = gate.withHandle({ ctx in
            nameStr.withCString { cName in
                ext4_bridge_link(ctx, targetIno, dirIno, cName)
            }
        }) else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        reply(rc == 0 ? name : nil, rc == 0 ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
    }

    public func renameItem(
        _ item: FSItem,
        inDirectory sourceDirectory: FSItem,
        named sourceName: FSFileName,
        to destinationName: FSFileName,
        inDirectory destinationDirectory: FSItem,
        overItem: FSItem?,
        replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        let oldDirIno = (sourceDirectory as? Ext4FSItem)?.inodeNumber ?? 2
        let newDirIno = (destinationDirectory as? Ext4FSItem)?.inodeNumber ?? 2
        guard let oldName = sourceName.string, !oldName.isEmpty,
              let newName = destinationName.string, !newName.isEmpty else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }

        guard let rc = gate.withHandle({ ctx in
            oldName.withCString { cOld in
                newName.withCString { cNew in
                    ext4_bridge_rename(ctx, oldDirIno, cOld, newDirIno, cNew)
                }
            }
        }) else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        reply(rc == 0 ? destinationName : nil, rc == 0 ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
    }

    public func removeItem(
        _ item: FSItem,
        named name: FSFileName,
        fromDirectory directory: FSItem,
        replyHandler reply: @escaping @Sendable ((any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        let dirIno = (directory as? Ext4FSItem)?.inodeNumber ?? 2
        guard let nameStr = name.string else {
            reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }

        guard let rc = gate.withHandle({ ctx in
            nameStr.withCString { cName in
                ext4_bridge_unlink(ctx, dirIno, cName)
            }
        }) else {
            reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        reply(rc == 0 ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
    }

    private func buildAttributes(from cAttrs: ext4_item_attrs_t) -> FSItem.Attributes {
        let attrs = FSItem.Attributes()
        attrs.fileID = FSItem.Identifier(rawValue: cAttrs.ino) ?? .invalid
        attrs.uid = cAttrs.uid
        attrs.gid = cAttrs.gid
        attrs.mode = cAttrs.mode
        attrs.size = cAttrs.size
        attrs.allocSize = cAttrs.alloc_size
        attrs.linkCount = cAttrs.link_count
        attrs.flags = cAttrs.flags
        attrs.accessTime = timespec(tv_sec: Int(cAttrs.atime_sec), tv_nsec: Int(cAttrs.atime_nsec))
        attrs.modifyTime = timespec(tv_sec: Int(cAttrs.mtime_sec), tv_nsec: Int(cAttrs.mtime_nsec))
        attrs.changeTime = timespec(tv_sec: Int(cAttrs.ctime_sec), tv_nsec: Int(cAttrs.ctime_nsec))
        attrs.birthTime = timespec(tv_sec: Int(cAttrs.btime_sec), tv_nsec: Int(cAttrs.btime_nsec))

        switch cAttrs.file_type {
        case 1: attrs.type = .file
        case 2: attrs.type = .directory
        case 3: attrs.type = .symlink
        default: attrs.type = .unknown
        }
        return attrs
    }

    public func getAttributes(
        _ desiredAttributes: FSItem.GetAttributesRequest,
        of item: FSItem,
        replyHandler reply: @escaping @Sendable (FSItem.Attributes?, (any Error)?) -> Void
    ) {
        let ino = (item as? Ext4FSItem)?.inodeNumber ?? 2
        let res: (Int32, ext4_item_attrs_t)? = gate.withHandle { ctx in
            var cAttrs = ext4_item_attrs_t()
            let rc = ext4_bridge_get_attrs(ctx, ino, &cAttrs)
            return (rc, cAttrs)
        }
        guard let (rc, cAttrs) = res else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc != 0 {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)))
            return
        }
        reply(buildAttributes(from: cAttrs), nil)
    }

    public func setAttributes(
        _ newAttributes: FSItem.SetAttributesRequest,
        on item: FSItem,
        replyHandler reply: @escaping @Sendable (FSItem.Attributes?, (any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }

        let ino = (item as? Ext4FSItem)?.inodeNumber ?? 2
        var cAttrs = ext4_item_attrs_t()
        var mask: UInt32 = 0
        var consumed: FSItem.Attribute = []

        if newAttributes.isValid(.mode) {
            cAttrs.mode = newAttributes.mode
            mask |= 0x01
            consumed.insert(.mode)
        }
        if newAttributes.isValid(.uid) {
            cAttrs.uid = newAttributes.uid
            mask |= 0x02
            consumed.insert(.uid)
        }
        if newAttributes.isValid(.gid) {
            cAttrs.gid = newAttributes.gid
            mask |= 0x04
            consumed.insert(.gid)
        }
        if newAttributes.isValid(.modifyTime) {
            cAttrs.mtime_sec = UInt64(max(0, newAttributes.modifyTime.tv_sec))
            cAttrs.mtime_nsec = UInt32(max(0, newAttributes.modifyTime.tv_nsec))
            mask |= 0x08
            consumed.insert(.modifyTime)
        }
        if newAttributes.isValid(.accessTime) {
            cAttrs.atime_sec = UInt64(max(0, newAttributes.accessTime.tv_sec))
            cAttrs.atime_nsec = UInt32(max(0, newAttributes.accessTime.tv_nsec))
            mask |= 0x10
            consumed.insert(.accessTime)
        }
        if newAttributes.isValid(.size) {
            cAttrs.size = newAttributes.size
            mask |= 0x20
            consumed.insert(.size)
        }

        let res: (Int32, ext4_item_attrs_t)? = gate.withHandle { ctx in
            if mask != 0 {
                var inAttrs = cAttrs
                let rc = ext4_bridge_set_attrs(ctx, ino, mask, &inAttrs)
                if rc != 0 { return (rc, ext4_item_attrs_t()) }
            }
            var updated = ext4_item_attrs_t()
            let getRc = ext4_bridge_get_attrs(ctx, ino, &updated)
            return (getRc, updated)
        }
        guard let (rc, updated) = res else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc != 0 {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
            return
        }
        if mask != 0 {
            newAttributes.consumedAttributes = consumed
        }
        reply(buildAttributes(from: updated), nil)
    }

    private func computeDirectoryVerifier(ctx: OpaquePointer, dirIno: UInt64) -> FSDirectoryVerifier {
        var dirAttrs = ext4_item_attrs_t()
        guard ext4_bridge_get_attrs(ctx, dirIno, &dirAttrs) == 0, dirAttrs.file_type == 2 else {
            return FSDirectoryVerifier(rawValue: 1)
        }
        let mixed = (dirAttrs.mtime_sec &<< 32) ^ UInt64(dirAttrs.mtime_nsec) ^ dirAttrs.ctime_sec ^ dirAttrs.size
        return FSDirectoryVerifier(rawValue: mixed == 0 ? 1 : mixed)
    }

    internal func directoryVerifier(for dirIno: UInt64) -> FSDirectoryVerifier {
        gate.withHandle { computeDirectoryVerifier(ctx: $0, dirIno: dirIno) } ?? FSDirectoryVerifier(rawValue: 1)
    }

    public func enumerateDirectory(
        _ directory: FSItem,
        startingAt cookie: FSDirectoryCookie,
        verifier: FSDirectoryVerifier,
        attributes: FSItem.GetAttributesRequest?,
        packer: FSDirectoryEntryPacker,
        replyHandler reply: @escaping @Sendable (FSDirectoryVerifier, (any Error)?) -> Void
    ) {
        let dirIno = (directory as? Ext4FSItem)?.inodeNumber ?? 2
        let res: (Int32, FSDirectoryVerifier)? = gate.withHandle { ctx in
            var dirAttrs = ext4_item_attrs_t()
            let attrRc = ext4_bridge_get_attrs(ctx, dirIno, &dirAttrs)
            if attrRc != 0 { return (attrRc, verifier) }
            if dirAttrs.file_type != 2 { return (-ENOTDIR, verifier) }

            let rc = ext4_bridge_readdir(ctx, dirIno, cookie.rawValue, { userCtx, cName, ino, fType, nextCookie in
                guard let userCtx = userCtx, let cName = cName else { return Int32(0) }
                let unmanagedPacker = Unmanaged<FSDirectoryEntryPacker>.fromOpaque(userCtx).takeUnretainedValue()
                let nameStr = String(cString: cName)
                let fn = FSFileName(string: nameStr)
                let itemType: FSItem.ItemType
                switch fType {
                case 1: itemType = .file
                case 2: itemType = .directory
                case 3: itemType = .symlink
                default: itemType = .unknown
                }
                let itemID = FSItem.Identifier(rawValue: ino) ?? .invalid
                let success = unmanagedPacker.packEntry(
                    name: fn,
                    itemType: itemType,
                    itemID: itemID,
                    nextCookie: FSDirectoryCookie(rawValue: nextCookie),
                    attributes: nil
                )
                return success ? Int32(1) : Int32(0)
            }, Unmanaged.passUnretained(packer).toOpaque())

            if rc != 0 { return (rc, verifier) }
            return (0, computeDirectoryVerifier(ctx: ctx, dirIno: dirIno))
        }
        guard let (rc, newVerifier) = res else {
            reply(verifier, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc != 0 {
            reply(verifier, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
            return
        }
        reply(newVerifier, nil)
    }

    public func readSymbolicLink(
        _ item: FSItem,
        replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void
    ) {
        let ino = (item as? Ext4FSItem)?.inodeNumber ?? 2
        let res: (Int32, String)? = gate.withHandle { ctx in
            var buf = [CChar](repeating: 0, count: 4096)
            var outLen: Int = 0
            let rc = ext4_bridge_readlink(ctx, ino, &buf, buf.count, &outLen)
            if rc == 0 {
                let target = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                return (0, target)
            }
            return (rc, "")
        }
        guard let (rc, target) = res else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(FSFileName(string: target), nil)
        } else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    // MARK: - FSVolumeReadWriteOperations
    public func read(
        from item: FSItem,
        at offset: off_t,
        length: Int,
        into buffer: FSMutableFileDataBuffer,
        replyHandler reply: @escaping @Sendable (Int, (any Error)?) -> Void
    ) {
        guard offset >= 0, length >= 0 else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        if length == 0 {
            reply(0, nil)
            return
        }

        let ino = (item as? Ext4FSItem)?.inodeNumber ?? 2
        let res: (Int, Int32)? = gate.withHandle { ctx in
            var actuallyRead: Int = 0
            var readErr: Int32 = 0
            buffer.withUnsafeMutableBytes { rawBuf in
                guard let baseAddr = rawBuf.baseAddress else {
                    readErr = -EINVAL
                    return
                }
                let clampedLen = min(length, rawBuf.count)
                var got: Int = 0
                let rc = ext4_bridge_read(ctx, ino, UInt64(offset), clampedLen, baseAddr, &got)
                if rc == 0 {
                    actuallyRead = got
                } else {
                    readErr = rc
                }
            }
            return (actuallyRead, readErr)
        }
        guard let (actuallyRead, readErr) = res else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }

        if readErr == 0 {
            reply(actuallyRead, nil)
        } else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(-readErr)))
        }
    }

    public func write(
        contents: Data,
        to item: FSItem,
        at offset: off_t,
        replyHandler reply: @escaping @Sendable (Int, (any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard offset >= 0 else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        if contents.isEmpty {
            reply(0, nil)
            return
        }

        let ino = (item as? Ext4FSItem)?.inodeNumber ?? 2
        let res: (Int, Int32)? = gate.withHandle { ctx in
            var written: Int = 0
            let rc = contents.withUnsafeBytes { rawBuf -> Int32 in
                guard let baseAddr = rawBuf.baseAddress else { return Int32(-EINVAL) }
                var outWritten: Int = 0
                let r = ext4_bridge_write(ctx, ino, UInt64(offset), contents.count, baseAddr, &outWritten)
                written = outWritten
                return r
            }
            return (written, rc)
        }
        guard let (written, rc) = res else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }

        if rc == 0 {
            reply(written, nil)
        } else {
            reply(written, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }
}

/// Read-only FSKit Volume backed by CLegacyFS (ReiserFS, UFS/UFS2, JFS, SquashFS, EROFS, ISO9660, CramFS, ROMFS, Minix, SysV)
@available(macOS 15.4, *)
public final class LegacyFSVolume: FSVolume, FSVolume.Operations, FSVolume.ReadWriteOperations, @unchecked Sendable {
    private let gate = VolumeHandleGate()
    public let blockResource: FSBlockDeviceResource?
    public let rawDevicePath: String
    public var isMounted: Bool { gate.isMounted }

    public init(volumeID: FSVolume.Identifier, volumeName: FSFileName, resource: FSBlockDeviceResource) {
        self.blockResource = resource
        self.rawDevicePath = "/dev/\(resource.bsdName)"
        super.init(volumeID: volumeID, volumeName: volumeName)
        _ = gate.mountIfNeeded { [self] in openViaResource(resource) }
    }

    private func openViaResource(_ resource: FSBlockDeviceResource) -> (OpaquePointer, FSBlockDeviceIOBridge?)? {
        let bridge = FSBlockDeviceIOBridge(resource: resource)
        let ctxPtr = Unmanaged.passUnretained(bridge).toOpaque()

        let readFn: legacyfs_read_fn = { rawCtx, offset, length, buffer in
            guard let rawCtx, let buffer else { return EINVAL }
            if length == 0 { return 0 }
            let box = Unmanaged<FSBlockDeviceIOBridge>.fromOpaque(rawCtx).takeUnretainedValue()
            let got = box.readInto(offset: offset, length: length, destination: buffer)
            return (got == length) ? 0 : EIO
        }

        var handle: OpaquePointer?
        let rc = legacyfs_open_io(readFn, ctxPtr, 0, LEGACYFS_KIND_UNKNOWN, &handle)
        guard rc == 0, let handle else { return nil }
        return (handle, bridge)
    }

    deinit {
        gate.unmount { legacyfs_close($0) }
    }

    public var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let caps = FSVolume.SupportedCapabilities()
        caps.supportsPersistentObjectIDs = true
        caps.supportsSymbolicLinks = true
        caps.supportsHardLinks = true
        return caps
    }

    public var volumeStatistics: FSStatFSResult {
        let stat = FSStatFSResult(fileSystemTypeName: "legacyfs")
        guard let cStat: legacyfs_statfs_t = gate.withHandle({ h in
            var s = legacyfs_statfs_t()
            _ = legacyfs_statfs(h, &s)
            return s
        }) else {
            stat.blockSize = 4096
            stat.ioSize = 65536
            return stat
        }
        let bsize = max(Int(cStat.block_size), 512)
        stat.blockSize = bsize
        stat.ioSize = max(bsize * 16, 65536)
        stat.totalBlocks = cStat.total_blocks
        stat.freeBlocks = 0
        stat.availableBlocks = 0
        stat.totalBytes = cStat.total_blocks * UInt64(bsize)
        stat.freeBytes = 0
        stat.availableBytes = 0
        return stat
    }

    public func mount(options: FSTaskOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        let ok = gate.mountIfNeeded { [self] in
            guard let resource = blockResource else { return nil }
            return openViaResource(resource)
        }
        reply(ok ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
    }

    public func unmount(replyHandler reply: @escaping @Sendable () -> Void) {
        gate.unmount { legacyfs_close($0) }
        reply()
    }

    public func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    public func reclaimItem(_ item: FSItem, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    public var maximumLinkCount: Int { 65000 }
    public var maximumNameLength: Int { 255 }
    public var restrictsOwnershipChanges: Bool { true }
    public var truncatesLongNames: Bool { false }

    public func activate(options: FSTaskOptions, replyHandler reply: @escaping @Sendable (FSItem?, (any Error)?) -> Void) {
        let rootIno = gate.withHandle { legacyfs_root_ino($0) } ?? 1
        reply(Ext4FSItem(inodeNumber: rootIno, itemType: 2), nil)
    }

    public func deactivate(options: FSDeactivateOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    public func lookupItem(named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard let nameStr = name.string, !nameStr.isEmpty else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let res: (Int32, UInt64)? = gate.withHandle { h in
            let dirIno = dirInoOpt ?? legacyfs_root_ino(h)
            var foundIno: UInt64 = 0
            let rc = nameStr.withCString { cName in
                legacyfs_lookup(h, dirIno, cName, &foundIno)
            }
            return (rc, foundIno)
        }
        guard let (rc, foundIno) = res else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(Ext4FSItem(inodeNumber: foundIno), name, nil)
        } else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func createItem(named name: FSFileName, type: FSItem.ItemType, inDirectory directory: FSItem, attributes newAttributes: FSItem.SetAttributesRequest, replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void) {
        reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
    }

    public func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem, attributes newAttributes: FSItem.SetAttributesRequest, linkContents contents: FSFileName, replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void) {
        reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
    }

    public func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void) {
        reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
    }

    public func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName, to destinationName: FSFileName, inDirectory destinationDirectory: FSItem, overItem: FSItem?, replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void) {
        reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
    }

    public func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
    }

    public func getAttributes(_ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem, replyHandler reply: @escaping @Sendable (FSItem.Attributes?, (any Error)?) -> Void) {
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let res: (Int32, legacyfs_attr_t)? = gate.withHandle { h in
            let ino = inoOpt ?? legacyfs_root_ino(h)
            var cAttr = legacyfs_attr_t()
            let rc = legacyfs_getattr(h, ino, &cAttr)
            return (rc, cAttr)
        }
        guard let (rc, cAttr) = res else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        guard rc == 0 else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
            return
        }

        let attrs = FSItem.Attributes()
        attrs.fileID = FSItem.Identifier(rawValue: cAttr.ino) ?? .invalid
        attrs.uid = cAttr.uid
        attrs.gid = cAttr.gid
        attrs.mode = cAttr.mode & ~UInt32(0o222)
        attrs.size = cAttr.size
        attrs.allocSize = cAttr.blocks_512 * 512
        attrs.linkCount = max(cAttr.nlink, 1)
        attrs.accessTime = timespec(tv_sec: Int(cAttr.atime_sec), tv_nsec: 0)
        attrs.modifyTime = timespec(tv_sec: Int(cAttr.mtime_sec), tv_nsec: 0)
        attrs.changeTime = timespec(tv_sec: Int(cAttr.ctime_sec), tv_nsec: 0)
        switch cAttr.ftype {
        case LEGACYFS_FT_REG: attrs.type = .file
        case LEGACYFS_FT_DIR: attrs.type = .directory
        case LEGACYFS_FT_SYMLINK: attrs.type = .symlink
        default: attrs.type = .unknown
        }
        reply(attrs, nil)
    }

    public func setAttributes(_ newAttributes: FSItem.SetAttributesRequest, on item: FSItem, replyHandler reply: @escaping @Sendable (FSItem.Attributes?, (any Error)?) -> Void) {
        reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
    }

    private final class LegacyDirPackContext {
        let packer: FSDirectoryEntryPacker
        let skipCount: UInt64
        var index: UInt64 = 0
        init(packer: FSDirectoryEntryPacker, skipCount: UInt64) {
            self.packer = packer
            self.skipCount = skipCount
        }
    }

    public func enumerateDirectory(
        _ directory: FSItem,
        startingAt cookie: FSDirectoryCookie,
        verifier: FSDirectoryVerifier,
        attributes: FSItem.GetAttributesRequest?,
        packer: FSDirectoryEntryPacker,
        replyHandler reply: @escaping @Sendable (FSDirectoryVerifier, (any Error)?) -> Void
    ) {
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let packCtx = LegacyDirPackContext(packer: packer, skipCount: cookie.rawValue)

        guard let rc = gate.withHandle({ h -> Int32 in
            let dirIno = dirInoOpt ?? legacyfs_root_ino(h)
            return legacyfs_readdir(h, dirIno, { rawCtx, cName, ino, ftype in
                guard let rawCtx, let cName else { return 0 }
                let ctx = Unmanaged<LegacyDirPackContext>.fromOpaque(rawCtx).takeUnretainedValue()
                let currentIdx = ctx.index
                ctx.index += 1
                if currentIdx < ctx.skipCount {
                    return 0
                }
                let itemType: FSItem.ItemType
                switch ftype {
                case LEGACYFS_FT_REG: itemType = .file
                case LEGACYFS_FT_DIR: itemType = .directory
                case LEGACYFS_FT_SYMLINK: itemType = .symlink
                default: itemType = .unknown
                }
                let ok = ctx.packer.packEntry(
                    name: FSFileName(string: String(cString: cName)),
                    itemType: itemType,
                    itemID: FSItem.Identifier(rawValue: ino) ?? .invalid,
                    nextCookie: FSDirectoryCookie(rawValue: currentIdx + 1),
                    attributes: nil
                )
                return ok ? 0 : 1
            }, Unmanaged.passUnretained(packCtx).toOpaque())
        }) else {
            reply(verifier, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }

        if rc < 0 {
            reply(verifier, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
            return
        }
        reply(FSDirectoryVerifier(rawValue: 1), nil)
    }

    public func readSymbolicLink(_ item: FSItem, replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void) {
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let res: (Int32, String)? = gate.withHandle { h in
            let ino = inoOpt ?? legacyfs_root_ino(h)
            var buf = [CChar](repeating: 0, count: 4096)
            var outLen: Int = 0
            let rc = legacyfs_readlink(h, ino, &buf, buf.count, &outLen)
            if rc == 0 {
                let target = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                return (0, target)
            }
            return (rc, "")
        }
        guard let (rc, target) = res else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(FSFileName(string: target), nil)
        } else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func read(from item: FSItem, at offset: off_t, length: Int, into buffer: FSMutableFileDataBuffer, replyHandler reply: @escaping @Sendable (Int, (any Error)?) -> Void) {
        guard offset >= 0, length >= 0 else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        if length == 0 {
            reply(0, nil)
            return
        }
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let res: (Int, Int32)? = gate.withHandle { h in
            let ino = inoOpt ?? legacyfs_root_ino(h)
            var actuallyRead = 0
            var readErr: Int32 = 0
            buffer.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else {
                    readErr = -EINVAL
                    return
                }
                let clampedLen = min(length, rawBuf.count)
                var got = 0
                let rc = legacyfs_read(h, ino, UInt64(offset), clampedLen, base, &got)
                if rc == 0 {
                    actuallyRead = got
                } else {
                    readErr = rc
                }
            }
            return (actuallyRead, readErr)
        }
        guard let (actuallyRead, readErr) = res else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if readErr == 0 {
            reply(actuallyRead, nil)
        } else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(-readErr)))
        }
    }

    public func write(contents: Data, to item: FSItem, at offset: off_t, replyHandler reply: @escaping @Sendable (Int, (any Error)?) -> Void) {
        reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
    }
}

/// FSKit Volume backed by CAppleExplorer (Classic HFS, HFS+ Backups.backupdb, APFS Snapshots, and opt-in HFS+ RW)
@available(macOS 15.4, *)
public final class AppleExplorerFSVolume: FSVolume, FSVolume.Operations, FSVolume.ReadWriteOperations, @unchecked Sendable {
    private let gate = VolumeHandleGate()
    public let blockResource: FSBlockDeviceResource?
    public let rawDevicePath: String
    public let isReadOnly: Bool
    public var isMounted: Bool { gate.isMounted }

    public init(volumeID: FSVolume.Identifier, volumeName: FSFileName, resource: FSBlockDeviceResource, readOnly: Bool = true) {
        self.blockResource = resource
        self.rawDevicePath = "/dev/\(resource.bsdName)"
        self.isReadOnly = readOnly || !resource.isWritable
        super.init(volumeID: volumeID, volumeName: volumeName)
        _ = gate.mountIfNeeded { [self] in openViaResource(resource) }
    }

    private func openViaResource(_ resource: FSBlockDeviceResource) -> (OpaquePointer, FSBlockDeviceIOBridge?)? {
        let bridge = FSBlockDeviceIOBridge(resource: resource)
        let ctxPtr = Unmanaged.passUnretained(bridge).toOpaque()
        let totalBytes = UInt64(max(resource.blockCount, 0)) * UInt64(max(resource.blockSize, 512))

        let readFn: aex_read_fn = { rawCtx, offset, length, buffer in
            guard let rawCtx, let buffer else { return Int32(-EINVAL) }
            if length == 0 { return 0 }
            let box = Unmanaged<FSBlockDeviceIOBridge>.fromOpaque(rawCtx).takeUnretainedValue()
            let got = box.readInto(offset: offset, length: length, destination: buffer)
            return (got == length) ? 0 : Int32(-EIO)
        }

        let writeFn: aex_write_fn = { rawCtx, offset, length, buffer in
            guard let rawCtx, let buffer else { return Int32(-EINVAL) }
            let box = Unmanaged<FSBlockDeviceIOBridge>.fromOpaque(rawCtx).takeUnretainedValue()
            return box.writeBytes(offset: offset, buffer: buffer, length: length)
        }

        var handle: OpaquePointer?
        let rc: Int32
        if isReadOnly {
            var opts = aex_open_options_t(partition_index: -1, volume_index: -1, snapshot_name: nil, password: nil, writable: 0)
            rc = aex_open_io(readFn, ctxPtr, totalBytes, &opts, &handle)
        } else {
            var opts = aex_open_options_t(partition_index: -1, volume_index: -1, snapshot_name: nil, password: nil, writable: 1)
            rc = aex_open_io_rw(readFn, writeFn, ctxPtr, totalBytes, &opts, &handle)
        }
        guard rc == 0, let handle else { return nil }
        return (handle, bridge)
    }

    deinit {
        gate.unmount { aex_close($0) }
    }

    public var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let caps = FSVolume.SupportedCapabilities()
        caps.supportsPersistentObjectIDs = true
        caps.supportsSymbolicLinks = true
        caps.supportsHardLinks = true
        return caps
    }

    public var volumeStatistics: FSStatFSResult {
        let stat = FSStatFSResult(fileSystemTypeName: "apple-explorer")
        let res: (Int32, UInt64, UInt64, UInt32)? = gate.withHandle { h in
            var totalBytes: UInt64 = 0
            var usedBytes: UInt64 = 0
            var blockSz: UInt32 = 4096
            let rc = aex_statfs(h, &totalBytes, &usedBytes, &blockSz)
            return (rc, totalBytes, usedBytes, blockSz)
        }
        guard let (rc, totalBytes, usedBytes, blockSz) = res else {
            stat.blockSize = 4096
            stat.ioSize = 65536
            return stat
        }
        let bsize = max(Int(blockSz), 512)
        let freeBytes = (rc == 0 && totalBytes >= usedBytes) ? (totalBytes - usedBytes) : 0
        stat.blockSize = bsize
        stat.ioSize = max(bsize * 16, 65536)
        stat.totalBlocks = totalBytes / UInt64(bsize)
        stat.freeBlocks = freeBytes / UInt64(bsize)
        stat.availableBlocks = freeBytes / UInt64(bsize)
        stat.totalBytes = totalBytes
        stat.freeBytes = freeBytes
        stat.availableBytes = freeBytes
        return stat
    }

    public func mount(options: FSTaskOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        let ok = gate.mountIfNeeded { [self] in
            guard let resource = blockResource else { return nil }
            return openViaResource(resource)
        }
        reply(ok ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
    }

    public func unmount(replyHandler reply: @escaping @Sendable () -> Void) {
        gate.unmount { aex_close($0) }
        reply()
    }

    public func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        guard !isReadOnly else {
            reply(nil)
            return
        }
        let rc = gate.withHandle { aex_sync($0) } ?? 0
        reply(rc == 0 ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
    }
    public func reclaimItem(_ item: FSItem, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) { reply(nil) }
    public var maximumLinkCount: Int { 65000 }
    public var maximumNameLength: Int { 255 }
    public var restrictsOwnershipChanges: Bool { true }
    public var truncatesLongNames: Bool { false }

    public func activate(options: FSTaskOptions, replyHandler reply: @escaping @Sendable (FSItem?, (any Error)?) -> Void) {
        let rootIno = gate.withHandle { aex_root_ino($0) } ?? 2
        reply(Ext4FSItem(inodeNumber: rootIno, itemType: 2), nil)
    }

    public func deactivate(options: FSDeactivateOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) { reply(nil) }

    public func lookupItem(named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard let nameStr = name.string, !nameStr.isEmpty else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let res: (Int32, UInt64)? = gate.withHandle { h in
            let dirIno = dirInoOpt ?? aex_root_ino(h)
            var foundIno: UInt64 = 0
            let rc = nameStr.withCString { cName in
                aex_lookup(h, dirIno, cName, &foundIno)
            }
            return (rc, foundIno)
        }
        guard let (rc, foundIno) = res else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(Ext4FSItem(inodeNumber: foundIno), name, nil)
        } else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func createItem(named name: FSFileName, type: FSItem.ItemType, inDirectory directory: FSItem, attributes newAttributes: FSItem.SetAttributesRequest, replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard !isReadOnly else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard let nameStr = name.string, !nameStr.isEmpty else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let isDir = (type == .directory)
        let mode = newAttributes.isValid(.mode) ? newAttributes.mode : (isDir ? 0o755 : 0o644)

        let res: (Int32, UInt64)? = gate.withHandle { h in
            let dirIno = dirInoOpt ?? aex_root_ino(h)
            var outIno: UInt64 = 0
            let rc = nameStr.withCString {
                isDir ? aex_mkdir(h, dirIno, $0, mode, &outIno)
                      : aex_create(h, dirIno, $0, mode, &outIno)
            }
            return (rc, outIno)
        }
        guard let (rc, outIno) = res else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(Ext4FSItem(inodeNumber: outIno, itemType: isDir ? 2 : 1), name, nil)
        } else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func createSymbolicLink(named name: FSFileName, inDirectory directory: FSItem, attributes newAttributes: FSItem.SetAttributesRequest, linkContents contents: FSFileName, replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard !isReadOnly else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard let nameStr = name.string, !nameStr.isEmpty, let targetStr = contents.string else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let res: (Int32, UInt64)? = gate.withHandle { h in
            let dirIno = dirInoOpt ?? aex_root_ino(h)
            var outIno: UInt64 = 0
            let rc = nameStr.withCString { cName in
                targetStr.withCString { cTarget in
                    aex_symlink(h, dirIno, cName, cTarget, &outIno)
                }
            }
            return (rc, outIno)
        }
        guard let (rc, outIno) = res else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(Ext4FSItem(inodeNumber: outIno, itemType: 3), name, nil)
        } else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func createLink(to item: FSItem, named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void) {
        reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(isReadOnly ? EROFS : ENOTSUP)))
    }

    public func renameItem(_ item: FSItem, inDirectory sourceDirectory: FSItem, named sourceName: FSFileName, to destinationName: FSFileName, inDirectory destinationDirectory: FSItem, overItem: FSItem?, replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void) {
        guard !isReadOnly else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard let oldName = sourceName.string, !oldName.isEmpty,
              let newName = destinationName.string, !newName.isEmpty else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let oldDirOpt = (sourceDirectory as? Ext4FSItem)?.inodeNumber
        let newDirOpt = (destinationDirectory as? Ext4FSItem)?.inodeNumber
        guard let rc = gate.withHandle({ h -> Int32 in
            let oldDir = oldDirOpt ?? aex_root_ino(h)
            let newDir = newDirOpt ?? aex_root_ino(h)
            return oldName.withCString { cOld in
                newName.withCString { cNew in
                    aex_rename(h, oldDir, cOld, newDir, cNew)
                }
            }
        }) else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        reply(rc == 0 ? destinationName : nil, rc == 0 ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
    }

    public func removeItem(_ item: FSItem, named name: FSFileName, fromDirectory directory: FSItem, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        guard !isReadOnly else {
            reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard let nameStr = name.string, !nameStr.isEmpty else {
            reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let knownDir = ((item as? Ext4FSItem)?.itemType == 2)
        let itemInoOpt = (item as? Ext4FSItem)?.inodeNumber
        guard let rc = gate.withHandle({ h -> Int32 in
            let dirIno = dirInoOpt ?? aex_root_ino(h)
            var isDir = knownDir
            if !isDir, let itemIno = itemInoOpt {
                var cAttr = aex_attr_t()
                if aex_getattr(h, itemIno, &cAttr) == 0 && cAttr.ftype == AEX_FT_DIR {
                    isDir = true
                }
            }
            return nameStr.withCString { cName in
                isDir ? aex_rmdir(h, dirIno, cName) : aex_unlink(h, dirIno, cName)
            }
        }) else {
            reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        reply(rc == 0 ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
    }

    private func buildAttributes(from cAttr: aex_attr_t) -> FSItem.Attributes {
        let attrs = FSItem.Attributes()
        attrs.fileID = FSItem.Identifier(rawValue: cAttr.ino) ?? .invalid
        attrs.uid = cAttr.uid
        attrs.gid = cAttr.gid
        attrs.mode = isReadOnly ? (cAttr.mode & ~UInt32(0o222)) : cAttr.mode
        attrs.size = cAttr.size
        attrs.allocSize = ((cAttr.size + 4095) / 4096) * 4096
        attrs.linkCount = max(cAttr.nlink, 1)
        attrs.accessTime = timespec(tv_sec: Int(cAttr.atime_sec), tv_nsec: 0)
        attrs.modifyTime = timespec(tv_sec: Int(cAttr.mtime_sec), tv_nsec: 0)
        attrs.changeTime = timespec(tv_sec: Int(cAttr.ctime_sec), tv_nsec: 0)
        switch cAttr.ftype {
        case AEX_FT_REG: attrs.type = .file
        case AEX_FT_DIR: attrs.type = .directory
        case AEX_FT_SYMLINK: attrs.type = .symlink
        default: attrs.type = .unknown
        }
        return attrs
    }

    public func getAttributes(_ desiredAttributes: FSItem.GetAttributesRequest, of item: FSItem, replyHandler reply: @escaping @Sendable (FSItem.Attributes?, (any Error)?) -> Void) {
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let res: (Int32, aex_attr_t)? = gate.withHandle { h in
            let ino = inoOpt ?? aex_root_ino(h)
            var cAttr = aex_attr_t()
            let rc = aex_getattr(h, ino, &cAttr)
            return (rc, cAttr)
        }
        guard let (rc, cAttr) = res else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        guard rc == 0 else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
            return
        }
        reply(buildAttributes(from: cAttr), nil)
    }

    public func setAttributes(_ newAttributes: FSItem.SetAttributesRequest, on item: FSItem, replyHandler reply: @escaping @Sendable (FSItem.Attributes?, (any Error)?) -> Void) {
        guard !isReadOnly else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let hasMode = newAttributes.isValid(.mode)
        let reqMode = hasMode ? newAttributes.mode : 0
        let hasAccessTime = newAttributes.isValid(.accessTime)
        let hasModifyTime = newAttributes.isValid(.modifyTime)
        let reqAt = hasAccessTime ? Int64(newAttributes.accessTime.tv_sec) : 0
        let reqMt = hasModifyTime ? Int64(newAttributes.modifyTime.tv_sec) : 0
        let hasSize = newAttributes.isValid(.size)
        let reqSize = hasSize ? newAttributes.size : 0

        let res: (Int32, aex_attr_t, FSItem.Attribute)? = gate.withHandle { h in
            let ino = inoOpt ?? aex_root_ino(h)
            var consumed: FSItem.Attribute = []
            if hasMode {
                let rc = aex_chmod(h, ino, reqMode)
                if rc != 0 { return (rc, aex_attr_t(), consumed) }
                consumed.insert(.mode)
            }
            if hasModifyTime || hasAccessTime {
                let rc = aex_utimens(h, ino, reqAt, reqMt)
                if rc != 0 { return (rc, aex_attr_t(), consumed) }
                if hasAccessTime { consumed.insert(.accessTime) }
                if hasModifyTime { consumed.insert(.modifyTime) }
            }
            if hasSize {
                let rc = aex_truncate(h, ino, reqSize)
                if rc != 0 { return (rc, aex_attr_t(), consumed) }
                consumed.insert(.size)
            }
            var cAttr = aex_attr_t()
            let getRc = aex_getattr(h, ino, &cAttr)
            return (getRc, cAttr, consumed)
        }
        guard let (rc, cAttr, consumed) = res else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc != 0 {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
            return
        }
        if !consumed.isEmpty {
            newAttributes.consumedAttributes = consumed
        }
        reply(buildAttributes(from: cAttr), nil)
    }

    private final class AEXDirPackContext {
        let packer: FSDirectoryEntryPacker
        let skipCount: UInt64
        var index: UInt64 = 0
        init(packer: FSDirectoryEntryPacker, skipCount: UInt64) {
            self.packer = packer
            self.skipCount = skipCount
        }
    }

    public func enumerateDirectory(
        _ directory: FSItem,
        startingAt cookie: FSDirectoryCookie,
        verifier: FSDirectoryVerifier,
        attributes: FSItem.GetAttributesRequest?,
        packer: FSDirectoryEntryPacker,
        replyHandler reply: @escaping @Sendable (FSDirectoryVerifier, (any Error)?) -> Void
    ) {
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let packCtx = AEXDirPackContext(packer: packer, skipCount: cookie.rawValue)

        guard let rc = gate.withHandle({ h -> Int32 in
            let dirIno = dirInoOpt ?? aex_root_ino(h)
            return aex_readdir(h, dirIno, { rawCtx, cName, ino, ftype in
                guard let rawCtx, let cName else { return 0 }
                let ctx = Unmanaged<AEXDirPackContext>.fromOpaque(rawCtx).takeUnretainedValue()
                let currentIdx = ctx.index
                ctx.index += 1
                if currentIdx < ctx.skipCount { return 0 }
                let itemType: FSItem.ItemType
                switch ftype {
                case AEX_FT_REG: itemType = .file
                case AEX_FT_DIR: itemType = .directory
                case AEX_FT_SYMLINK: itemType = .symlink
                default: itemType = .unknown
                }
                let ok = ctx.packer.packEntry(
                    name: FSFileName(string: String(cString: cName)),
                    itemType: itemType,
                    itemID: FSItem.Identifier(rawValue: ino) ?? .invalid,
                    nextCookie: FSDirectoryCookie(rawValue: currentIdx + 1),
                    attributes: nil
                )
                return ok ? 0 : 1
            }, Unmanaged.passUnretained(packCtx).toOpaque())
        }) else {
            reply(verifier, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }

        if rc < 0 {
            reply(verifier, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
            return
        }
        reply(FSDirectoryVerifier(rawValue: 1), nil)
    }

    public func readSymbolicLink(_ item: FSItem, replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void) {
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let res: (Int32, String)? = gate.withHandle { h in
            let ino = inoOpt ?? aex_root_ino(h)
            var buf = [CChar](repeating: 0, count: 4096)
            var outLen = 0
            let rc = aex_readlink(h, ino, &buf, buf.count, &outLen)
            if rc == 0 {
                let target = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                return (0, target)
            }
            return (rc, "")
        }
        guard let (rc, target) = res else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(FSFileName(string: target), nil)
        } else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func read(from item: FSItem, at offset: off_t, length: Int, into buffer: FSMutableFileDataBuffer, replyHandler reply: @escaping @Sendable (Int, (any Error)?) -> Void) {
        guard offset >= 0, length >= 0 else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        if length == 0 {
            reply(0, nil)
            return
        }
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let res: (Int, Int32)? = gate.withHandle { h in
            let ino = inoOpt ?? aex_root_ino(h)
            var actuallyRead = 0
            var readErr: Int32 = 0
            buffer.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else { readErr = -EINVAL; return }
                let clampedLen = min(length, rawBuf.count)
                var got = 0
                let rc = aex_read(h, ino, UInt64(offset), clampedLen, base, &got)
                if rc == 0 { actuallyRead = got } else { readErr = rc }
            }
            return (actuallyRead, readErr)
        }
        guard let (actuallyRead, readErr) = res else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if readErr == 0 {
            reply(actuallyRead, nil)
        } else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(-readErr)))
        }
    }

    public func write(contents: Data, to item: FSItem, at offset: off_t, replyHandler reply: @escaping @Sendable (Int, (any Error)?) -> Void) {
        guard !isReadOnly else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard offset >= 0 else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        if contents.isEmpty {
            reply(0, nil)
            return
        }
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let res: (Int, Int32)? = gate.withHandle { h in
            let ino = inoOpt ?? aex_root_ino(h)
            var written = 0
            let rc = contents.withUnsafeBytes { rawBuf -> Int32 in
                guard let base = rawBuf.baseAddress else { return -EINVAL }
                var outW = 0
                let r = aex_write(h, ino, UInt64(offset), contents.count, base, &outW)
                written = outW
                return r
            }
            return (written, rc)
        }
        guard let (written, rc) = res else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(written, nil)
        } else {
            reply(written, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }
}

/// Read-write FSKit Volume backed by CCowFS (XFS v4/v5 and Btrfs Copy-on-Write)
@available(macOS 15.4, *)
public final class CowFSKitVolume: FSVolume, FSVolume.Operations, FSVolume.ReadWriteOperations, @unchecked Sendable {
    private let gate = VolumeHandleGate()
    public let kind: cowfs_kind_t
    public let blockResource: FSBlockDeviceResource?
    public let rawDevicePath: String
    public let isReadOnly: Bool
    public var isMounted: Bool { gate.isMounted }

    public init(volumeID: FSVolume.Identifier, volumeName: FSFileName, kind: cowfs_kind_t, devicePath: String, readOnly: Bool = false) {
        self.kind = kind
        self.blockResource = nil
        self.rawDevicePath = devicePath
        self.isReadOnly = readOnly
        super.init(volumeID: volumeID, volumeName: volumeName)

        var handle: OpaquePointer?
        if cowfs_mount_path(kind, devicePath, readOnly ? 1 : 0, &handle) == 0, let handle {
            gate.setHandle(handle, ioBridge: nil)
        }
    }

    public init(volumeID: FSVolume.Identifier, volumeName: FSFileName, kind: cowfs_kind_t, resource: FSBlockDeviceResource, readOnly: Bool = false) {
        self.kind = kind
        self.blockResource = resource
        self.rawDevicePath = "/dev/\(resource.bsdName)"
        self.isReadOnly = readOnly || !resource.isWritable
        super.init(volumeID: volumeID, volumeName: volumeName)
        _ = gate.mountIfNeeded { [self] in openViaResource(resource) }
    }

    private func openViaResource(_ resource: FSBlockDeviceResource) -> (OpaquePointer, FSBlockDeviceIOBridge?)? {
        let bridge = FSBlockDeviceIOBridge(resource: resource)
        let ctxPtr = Unmanaged.passUnretained(bridge).toOpaque()
        let totalBytes = UInt64(max(resource.blockCount, 0)) * UInt64(max(resource.blockSize, 512))

        let readFn: cowfs_io_read_fn = { rawCtx, offset, length, buffer in
            guard let rawCtx, let buffer else { return Int32(-EINVAL) }
            if length == 0 { return 0 }
            let box = Unmanaged<FSBlockDeviceIOBridge>.fromOpaque(rawCtx).takeUnretainedValue()
            let got = box.readInto(offset: offset, length: length, destination: buffer)
            return (got == length) ? 0 : Int32(-EIO)
        }

        let writeFn: cowfs_io_write_fn = { rawCtx, offset, length, buffer in
            guard let rawCtx, let buffer else { return Int32(-EINVAL) }
            let box = Unmanaged<FSBlockDeviceIOBridge>.fromOpaque(rawCtx).takeUnretainedValue()
            return box.writeBytes(offset: offset, buffer: buffer, length: length)
        }

        let flushFn: cowfs_io_flush_fn = { rawCtx in
            guard let rawCtx else { return 0 }
            let box = Unmanaged<FSBlockDeviceIOBridge>.fromOpaque(rawCtx).takeUnretainedValue()
            do {
                try box.resource.metadataFlush()
                return 0
            } catch {
                return Int32(-EIO)
            }
        }

        var handle: OpaquePointer?
        let rc = cowfs_mount_io(
            kind,
            totalBytes,
            isReadOnly ? 1 : 0,
            ctxPtr,
            readFn,
            isReadOnly ? nil : writeFn,
            flushFn,
            &handle
        )
        guard rc == 0, let handle else { return nil }
        return (handle, bridge)
    }

    deinit {
        gate.unmount { cowfs_unmount($0) }
    }

    public var supportedVolumeCapabilities: FSVolume.SupportedCapabilities {
        let caps = FSVolume.SupportedCapabilities()
        caps.supportsPersistentObjectIDs = true
        caps.supportsSymbolicLinks = true
        caps.supportsJournal = true
        caps.supportsActiveJournal = true
        return caps
    }

    public var volumeStatistics: FSStatFSResult {
        let fsName = (kind == COWFS_KIND_XFS) ? "xfs" : "btrfs"
        let stat = FSStatFSResult(fileSystemTypeName: fsName)
        let res: (UInt64, UInt64, UInt32)? = gate.withHandle { h in
            var totalBytes: UInt64 = 0
            var freeBytes: UInt64 = 0
            var bsize: UInt32 = 4096
            _ = cowfs_statfs(h, &totalBytes, &freeBytes, &bsize)
            return (totalBytes, freeBytes, bsize)
        }
        guard let (totalBytes, freeBytes, bsize) = res else {
            stat.blockSize = 4096
            stat.ioSize = 65536
            return stat
        }
        let bs = max(Int(bsize), 512)
        stat.blockSize = bs
        stat.ioSize = max(bs * 16, 65536)
        stat.totalBytes = totalBytes
        stat.freeBytes = freeBytes
        stat.availableBytes = freeBytes
        stat.totalBlocks = totalBytes / UInt64(bs)
        stat.freeBlocks = freeBytes / UInt64(bs)
        stat.availableBlocks = freeBytes / UInt64(bs)
        return stat
    }

    public func mount(options: FSTaskOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        var mountErr: Int32 = -EIO
        let ok = gate.mountIfNeeded { [self] in
            if let resource = blockResource {
                return openViaResource(resource)
            }
            var handle: OpaquePointer?
            let rc = cowfs_mount_path(kind, rawDevicePath, isReadOnly ? 1 : 0, &handle)
            mountErr = rc
            guard rc == 0, let handle else { return nil }
            return (handle, nil)
        }
        reply(ok ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(-mountErr)))
    }

    public func unmount(replyHandler reply: @escaping @Sendable () -> Void) {
        gate.unmount { cowfs_unmount($0) }
        reply()
    }

    public func synchronize(flags: FSSyncFlags, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        let rc = gate.withHandle { cowfs_sync($0) } ?? 0
        reply(rc == 0 ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
    }

    public func reclaimItem(_ item: FSItem, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    public var maximumLinkCount: Int { 65000 }
    public var maximumNameLength: Int { 255 }
    public var restrictsOwnershipChanges: Bool { true }
    public var truncatesLongNames: Bool { false }

    public func activate(options: FSTaskOptions, replyHandler reply: @escaping @Sendable (FSItem?, (any Error)?) -> Void) {
        let rootIno = gate.withHandle { cowfs_root_ino($0) } ?? 256
        reply(Ext4FSItem(inodeNumber: rootIno, itemType: 2), nil)
    }

    public func deactivate(options: FSDeactivateOptions, replyHandler reply: @escaping @Sendable ((any Error)?) -> Void) {
        reply(nil)
    }

    public func lookupItem(named name: FSFileName, inDirectory directory: FSItem, replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void) {
        guard let nameStr = name.string, !nameStr.isEmpty else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let res: (Int32, UInt64)? = gate.withHandle { h in
            let dirIno = dirInoOpt ?? cowfs_root_ino(h)
            var foundIno: UInt64 = 0
            let rc = nameStr.withCString { cowfs_lookup(h, dirIno, $0, &foundIno) }
            return (rc, foundIno)
        }
        guard let (rc, foundIno) = res else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(Ext4FSItem(inodeNumber: foundIno), name, nil)
        } else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func createItem(
        named name: FSFileName,
        type: FSItem.ItemType,
        inDirectory directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard let nameStr = name.string, !nameStr.isEmpty else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let isDir = (type == .directory)
        let mode = newAttributes.isValid(.mode) ? newAttributes.mode : (isDir ? 0o755 : 0o644)

        let res: (Int32, UInt64)? = gate.withHandle { h in
            let dirIno = dirInoOpt ?? cowfs_root_ino(h)
            var outIno: UInt64 = 0
            let rc = nameStr.withCString {
                isDir ? cowfs_mkdir(h, dirIno, $0, mode, &outIno)
                      : cowfs_create(h, dirIno, $0, mode, &outIno)
            }
            return (rc, outIno)
        }
        guard let (rc, outIno) = res else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(Ext4FSItem(inodeNumber: outIno, itemType: isDir ? 2 : 1), name, nil)
        } else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func createSymbolicLink(
        named name: FSFileName,
        inDirectory directory: FSItem,
        attributes newAttributes: FSItem.SetAttributesRequest,
        linkContents contents: FSFileName,
        replyHandler reply: @escaping @Sendable (FSItem?, FSFileName?, (any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard let nameStr = name.string, !nameStr.isEmpty, let targetStr = contents.string else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let res: (Int32, UInt64)? = gate.withHandle { h in
            let dirIno = dirInoOpt ?? cowfs_root_ino(h)
            var outIno: UInt64 = 0
            let rc = nameStr.withCString { cName in
                targetStr.withCString { cTarget in
                    cowfs_symlink(h, dirIno, cName, cTarget, &outIno)
                }
            }
            return (rc, outIno)
        }
        guard let (rc, outIno) = res else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(Ext4FSItem(inodeNumber: outIno, itemType: 3), name, nil)
        } else {
            reply(nil, nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func createLink(
        to item: FSItem,
        named name: FSFileName,
        inDirectory directory: FSItem,
        replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void
    ) {
        reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(ENOTSUP)))
    }

    public func renameItem(
        _ item: FSItem,
        inDirectory sourceDirectory: FSItem,
        named sourceName: FSFileName,
        to destinationName: FSFileName,
        inDirectory destinationDirectory: FSItem,
        overItem: FSItem?,
        replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard let oldName = sourceName.string, !oldName.isEmpty,
              let newName = destinationName.string, !newName.isEmpty else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let oldDirOpt = (sourceDirectory as? Ext4FSItem)?.inodeNumber
        let newDirOpt = (destinationDirectory as? Ext4FSItem)?.inodeNumber
        guard let rc = gate.withHandle({ h -> Int32 in
            let oldDir = oldDirOpt ?? cowfs_root_ino(h)
            let newDir = newDirOpt ?? cowfs_root_ino(h)
            return oldName.withCString { cOld in
                newName.withCString { cNew in
                    cowfs_rename(h, oldDir, cOld, newDir, cNew)
                }
            }
        }) else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        reply(rc == 0 ? destinationName : nil, rc == 0 ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
    }

    public func removeItem(
        _ item: FSItem,
        named name: FSFileName,
        fromDirectory directory: FSItem,
        replyHandler reply: @escaping @Sendable ((any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard let nameStr = name.string, !nameStr.isEmpty else {
            reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let knownDir = ((item as? Ext4FSItem)?.itemType == 2)
        let itemInoOpt = (item as? Ext4FSItem)?.inodeNumber
        guard let rc = gate.withHandle({ h -> Int32 in
            let dirIno = dirInoOpt ?? cowfs_root_ino(h)
            var isDir = knownDir
            if !isDir, let itemIno = itemInoOpt {
                var cAttrs = cowfs_item_attrs_t()
                if cowfs_getattr(h, itemIno, &cAttrs) == 0 && cAttrs.file_type == 2 {
                    isDir = true
                }
            }
            return nameStr.withCString { cName in
                isDir ? cowfs_rmdir(h, dirIno, cName) : cowfs_unlink(h, dirIno, cName)
            }
        }) else {
            reply(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        reply(rc == 0 ? nil : NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
    }

    private func buildAttributes(from cAttrs: cowfs_item_attrs_t) -> FSItem.Attributes {
        let attrs = FSItem.Attributes()
        attrs.fileID = FSItem.Identifier(rawValue: cAttrs.ino) ?? .invalid
        attrs.uid = cAttrs.uid
        attrs.gid = cAttrs.gid
        attrs.mode = isReadOnly ? (cAttrs.mode & ~UInt32(0o222)) : cAttrs.mode
        attrs.size = cAttrs.size
        attrs.allocSize = cAttrs.alloc_size
        attrs.linkCount = max(cAttrs.nlink, 1)
        attrs.accessTime = timespec(tv_sec: Int(cAttrs.atime_sec), tv_nsec: 0)
        attrs.modifyTime = timespec(tv_sec: Int(cAttrs.mtime_sec), tv_nsec: 0)
        attrs.changeTime = timespec(tv_sec: Int(cAttrs.ctime_sec), tv_nsec: 0)
        switch cAttrs.file_type {
        case 1: attrs.type = .file
        case 2: attrs.type = .directory
        case 3: attrs.type = .symlink
        default: attrs.type = .unknown
        }
        return attrs
    }

    public func getAttributes(
        _ desiredAttributes: FSItem.GetAttributesRequest,
        of item: FSItem,
        replyHandler reply: @escaping @Sendable (FSItem.Attributes?, (any Error)?) -> Void
    ) {
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let res: (Int32, cowfs_item_attrs_t)? = gate.withHandle { h in
            let ino = inoOpt ?? cowfs_root_ino(h)
            var cAttrs = cowfs_item_attrs_t()
            let rc = cowfs_getattr(h, ino, &cAttrs)
            return (rc, cAttrs)
        }
        guard let (rc, cAttrs) = res else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        guard rc == 0 else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
            return
        }
        reply(buildAttributes(from: cAttrs), nil)
    }

    public func setAttributes(
        _ newAttributes: FSItem.SetAttributesRequest,
        on item: FSItem,
        replyHandler reply: @escaping @Sendable (FSItem.Attributes?, (any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        var cAttrs = cowfs_item_attrs_t()
        var mask: UInt32 = 0
        var consumed: FSItem.Attribute = []

        if newAttributes.isValid(.mode) {
            cAttrs.mode = newAttributes.mode
            mask |= UInt32(COWFS_ATTR_MODE)
            consumed.insert(.mode)
        }
        if newAttributes.isValid(.uid) {
            cAttrs.uid = newAttributes.uid
            mask |= UInt32(COWFS_ATTR_UID)
            consumed.insert(.uid)
        }
        if newAttributes.isValid(.gid) {
            cAttrs.gid = newAttributes.gid
            mask |= UInt32(COWFS_ATTR_GID)
            consumed.insert(.gid)
        }
        if newAttributes.isValid(.modifyTime) {
            cAttrs.mtime_sec = Int64(newAttributes.modifyTime.tv_sec)
            mask |= UInt32(COWFS_ATTR_MTIME)
            consumed.insert(.modifyTime)
        }
        if newAttributes.isValid(.accessTime) {
            cAttrs.atime_sec = Int64(newAttributes.accessTime.tv_sec)
            mask |= UInt32(COWFS_ATTR_ATIME)
            consumed.insert(.accessTime)
        }
        if newAttributes.isValid(.size) {
            cAttrs.size = newAttributes.size
            mask |= UInt32(COWFS_ATTR_SIZE)
            consumed.insert(.size)
        }

        let res: (Int32, cowfs_item_attrs_t)? = gate.withHandle { h in
            let ino = inoOpt ?? cowfs_root_ino(h)
            if mask != 0 {
                var inAttrs = cAttrs
                let rc = cowfs_setattr(h, ino, mask, &inAttrs)
                if rc != 0 { return (rc, cowfs_item_attrs_t()) }
            }
            var updated = cowfs_item_attrs_t()
            let getRc = cowfs_getattr(h, ino, &updated)
            return (getRc, updated)
        }
        guard let (rc, updated) = res else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc != 0 {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
            return
        }
        if mask != 0 {
            newAttributes.consumedAttributes = consumed
        }
        reply(buildAttributes(from: updated), nil)
    }

    private func computeDirectoryVerifier(handle h: OpaquePointer, dirIno: UInt64) -> FSDirectoryVerifier {
        var cAttrs = cowfs_item_attrs_t()
        guard cowfs_getattr(h, dirIno, &cAttrs) == 0, cAttrs.file_type == 2 else {
            return FSDirectoryVerifier(rawValue: 1)
        }
        let mixed = (UInt64(bitPattern: cAttrs.mtime_sec) &<< 32) ^ UInt64(bitPattern: cAttrs.ctime_sec) ^ cAttrs.size
        return FSDirectoryVerifier(rawValue: mixed == 0 ? 1 : mixed)
    }

    internal func directoryVerifier(for dirIno: UInt64) -> FSDirectoryVerifier {
        gate.withHandle { computeDirectoryVerifier(handle: $0, dirIno: dirIno) } ?? FSDirectoryVerifier(rawValue: 1)
    }

    public func enumerateDirectory(
        _ directory: FSItem,
        startingAt cookie: FSDirectoryCookie,
        verifier: FSDirectoryVerifier,
        attributes: FSItem.GetAttributesRequest?,
        packer: FSDirectoryEntryPacker,
        replyHandler reply: @escaping @Sendable (FSDirectoryVerifier, (any Error)?) -> Void
    ) {
        let dirInoOpt = (directory as? Ext4FSItem)?.inodeNumber
        let res: (Int32, FSDirectoryVerifier)? = gate.withHandle { h in
            let dirIno = dirInoOpt ?? cowfs_root_ino(h)
            var dirAttrs = cowfs_item_attrs_t()
            let attrRc = cowfs_getattr(h, dirIno, &dirAttrs)
            if attrRc != 0 { return (attrRc, verifier) }
            if dirAttrs.file_type != 2 { return (-ENOTDIR, verifier) }
            let rc = cowfs_readdir(h, dirIno, cookie.rawValue, { userCtx, cName, ino, fType, nextCookie in
                guard let userCtx, let cName else { return 0 }
                let unmanagedPacker = Unmanaged<FSDirectoryEntryPacker>.fromOpaque(userCtx).takeUnretainedValue()
                let itemType: FSItem.ItemType
                switch fType {
                case 1: itemType = .file
                case 2: itemType = .directory
                case 3: itemType = .symlink
                default: itemType = .unknown
                }
                let ok = unmanagedPacker.packEntry(
                    name: FSFileName(string: String(cString: cName)),
                    itemType: itemType,
                    itemID: FSItem.Identifier(rawValue: ino) ?? .invalid,
                    nextCookie: FSDirectoryCookie(rawValue: nextCookie),
                    attributes: nil
                )
                return ok ? 0 : 1
            }, Unmanaged.passUnretained(packer).toOpaque())
            if rc != 0 { return (rc, verifier) }
            return (0, computeDirectoryVerifier(handle: h, dirIno: dirIno))
        }
        guard let (rc, newVerifier) = res else {
            reply(verifier, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc != 0 {
            reply(verifier, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
            return
        }
        reply(newVerifier, nil)
    }

    public func readSymbolicLink(_ item: FSItem, replyHandler reply: @escaping @Sendable (FSFileName?, (any Error)?) -> Void) {
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let res: (Int32, String)? = gate.withHandle { h in
            let ino = inoOpt ?? cowfs_root_ino(h)
            var buf = [CChar](repeating: 0, count: 4096)
            var outLen: Int = 0
            let rc = cowfs_readlink(h, ino, &buf, buf.count, &outLen)
            if rc == 0 {
                let target = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                return (0, target)
            }
            return (rc, "")
        }
        guard let (rc, target) = res else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(FSFileName(string: target), nil)
        } else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }

    public func read(
        from item: FSItem,
        at offset: off_t,
        length: Int,
        into buffer: FSMutableFileDataBuffer,
        replyHandler reply: @escaping @Sendable (Int, (any Error)?) -> Void
    ) {
        guard offset >= 0, length >= 0 else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        if length == 0 {
            reply(0, nil)
            return
        }
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let res: (Int, Int32)? = gate.withHandle { h in
            let ino = inoOpt ?? cowfs_root_ino(h)
            var actuallyRead = 0
            var readErr: Int32 = 0
            buffer.withUnsafeMutableBytes { rawBuf in
                guard let base = rawBuf.baseAddress else {
                    readErr = -EINVAL
                    return
                }
                let clampedLen = min(length, rawBuf.count)
                var got = 0
                let rc = cowfs_read(h, ino, UInt64(offset), clampedLen, base, &got)
                if rc == 0 {
                    actuallyRead = got
                } else {
                    readErr = rc
                }
            }
            return (actuallyRead, readErr)
        }
        guard let (actuallyRead, readErr) = res else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if readErr == 0 {
            reply(actuallyRead, nil)
        } else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(-readErr)))
        }
    }

    public func write(
        contents: Data,
        to item: FSItem,
        at offset: off_t,
        replyHandler reply: @escaping @Sendable (Int, (any Error)?) -> Void
    ) {
        guard !isReadOnly else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EROFS)))
            return
        }
        guard offset >= 0 else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }
        if contents.isEmpty {
            reply(0, nil)
            return
        }
        let inoOpt = (item as? Ext4FSItem)?.inodeNumber
        let res: (Int, Int32)? = gate.withHandle { h in
            let ino = inoOpt ?? cowfs_root_ino(h)
            var written = 0
            let rc = contents.withUnsafeBytes { rawBuf -> Int32 in
                guard let base = rawBuf.baseAddress else { return -EINVAL }
                var outW = 0
                let r = cowfs_write(h, ino, UInt64(offset), contents.count, base, &outW)
                written = outW
                return r
            }
            return (written, rc)
        }
        guard let (written, rc) = res else {
            reply(0, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
            return
        }
        if rc == 0 {
            reply(written, nil)
        } else {
            reply(written, NSError(domain: NSPOSIXErrorDomain, code: Int(-rc)))
        }
    }
}

/// Native FSKit Unary File System Extension (Read-Write ext2/3/4, XFS, Btrfs, and Read-Only legacyfs formats)
@available(macOS 15.4, *)
public final class Ext4FSUnaryFileSystem: FSUnaryFileSystem, FSUnaryFileSystemOperations, @unchecked Sendable {
    private enum ManagedVolume {
        case ext4(Ext4FSVolume)
        case cow(CowFSKitVolume)
        case legacy(LegacyFSVolume)
        case apple(AppleExplorerFSVolume)

        func unmount(replyHandler: @escaping @Sendable () -> Void) {
            switch self {
            case .ext4(let v): v.unmount(replyHandler: replyHandler)
            case .cow(let v): v.unmount(replyHandler: replyHandler)
            case .legacy(let v): v.unmount(replyHandler: replyHandler)
            case .apple(let v): v.unmount(replyHandler: replyHandler)
            }
        }
    }

    private let registryLock = NSLock()
    private var volumesByResourceKey: [String: ManagedVolume] = [:]

    public var activeVolume: Ext4FSVolume?
    public var activeCowVolume: CowFSKitVolume?
    public var activeLegacyVolume: LegacyFSVolume?
    public var activeAppleVolume: AppleExplorerFSVolume?

    public override init() {
        super.init()
    }

    private func resourceKey(for resource: FSResource) -> String? {
        if let blockResource = resource as? FSBlockDeviceResource {
            return blockResource.bsdName
        }
        return nil
    }

    private func registerVolume(_ managed: ManagedVolume, for resource: FSBlockDeviceResource) {
        registryLock.lock()
        volumesByResourceKey[resource.bsdName] = managed
        switch managed {
        case .ext4(let v): activeVolume = v
        case .cow(let v): activeCowVolume = v
        case .legacy(let v): activeLegacyVolume = v
        case .apple(let v): activeAppleVolume = v
        }
        registryLock.unlock()
    }

    public func probeResource(
        resource: FSResource,
        replyHandler reply: @escaping @Sendable (FSProbeResult?, (any Error)?) -> Void
    ) {
        guard let blockResource = resource as? FSBlockDeviceResource else {
            reply(FSProbeResult.notRecognized, nil)
            return
        }

        let reader = FSBlockDeviceIOBridge(resource: blockResource)
        let probeResult = SuperblockProbe.probe(reader: reader) ?? SuperblockProbe.probe(path: "/dev/\(blockResource.bsdName)")
        if let probe = probeResult, probe.fileSystem.isFSKitCapable {
            let containerID = FSContainerIdentifier()
            let label = probe.label ?? probe.fileSystem.displayName
            let recognized = FSProbeResult.recognized(name: label, containerID: containerID)
            reply(recognized, nil)
        } else {
            reply(FSProbeResult.notRecognized, nil)
        }
    }

    private static func taskOptionTokens(from options: FSTaskOptions) -> [String] {
        options.taskOptions.flatMap { raw in
            raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        }
    }

    private static func requestsReadOnly(options: FSTaskOptions) -> Bool {
        let tokens = taskOptionTokens(from: options)
        return tokens.contains("rdonly") || tokens.contains("ro") || tokens.contains("-r")
    }

    private static func requestsReadWrite(options: FSTaskOptions) -> Bool {
        let tokens = taskOptionTokens(from: options)
        return tokens.contains("rw")
    }

    public func loadResource(
        resource: FSResource,
        options: FSTaskOptions,
        replyHandler reply: @escaping @Sendable (FSVolume?, (any Error)?) -> Void
    ) {
        guard let blockResource = resource as? FSBlockDeviceResource else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL)))
            return
        }

        let reader = FSBlockDeviceIOBridge(resource: blockResource)
        guard let probe = SuperblockProbe.probe(reader: reader) ?? SuperblockProbe.probe(path: "/dev/\(blockResource.bsdName)"),
              probe.fileSystem.isFSKitCapable else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EINVAL), userInfo: [NSLocalizedDescriptionKey: "Unrecognized or unsupported filesystem"]))
            return
        }
        let volumeID = FSVolume.Identifier()
        let volumeName = FSFileName(string: probe.label ?? probe.fileSystem.displayName)
        let requestedReadOnly = Self.requestsReadOnly(options: options)
        let requestedReadWrite = Self.requestsReadWrite(options: options)
        let readOnly = !blockResource.isWritable || probe.fileSystem.isReadOnlySupported || requestedReadOnly

        if probe.fileSystem.isCowFS {
            if readOnly || !requestedReadWrite {
                let legacyVol = LegacyFSVolume(
                    volumeID: volumeID,
                    volumeName: volumeName,
                    resource: blockResource
                )
                if legacyVol.isMounted {
                    registerVolume(.legacy(legacyVol), for: blockResource)
                    reply(legacyVol, nil)
                    return
                }
            }
            let cowKind: cowfs_kind_t = (probe.fileSystem == .xfs) ? COWFS_KIND_XFS : COWFS_KIND_BTRFS
            let cowVol = CowFSKitVolume(
                volumeID: volumeID,
                volumeName: volumeName,
                kind: cowKind,
                resource: blockResource,
                readOnly: readOnly || !requestedReadWrite
            )
            guard cowVol.isMounted else {
                reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "Failed to load \(probe.fileSystem.displayName) volume"]))
                return
            }
            registerVolume(.cow(cowVol), for: blockResource)
            reply(cowVol, nil)
            return
        }

        if probe.fileSystem == .hfs || probe.fileSystem == .hfsplus {
            // Fail closed: Classic HFS is always read-only, and HFS+ defaults to read-only
            // unless explicitly requested as rw AND verified clean/unjournaled/non-Time-Machine.
            let devPath = "/dev/\(blockResource.bsdName)"
            let allowHFSPlusRW = (probe.fileSystem == .hfsplus) &&
                                 !readOnly &&
                                 requestedReadWrite &&
                                 BackupBundleManager.shared.canMountReadWrite(target: devPath)
            let wantReadOnly = !allowHFSPlusRW
            var appleVol = AppleExplorerFSVolume(
                volumeID: volumeID,
                volumeName: volumeName,
                resource: blockResource,
                readOnly: wantReadOnly
            )
            if !appleVol.isMounted && !wantReadOnly {
                appleVol = AppleExplorerFSVolume(
                    volumeID: volumeID,
                    volumeName: volumeName,
                    resource: blockResource,
                    readOnly: true
                )
            }
            guard appleVol.isMounted else {
                reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "Failed to load \(probe.fileSystem.displayName) volume"]))
                return
            }
            registerVolume(.apple(appleVol), for: blockResource)
            reply(appleVol, nil)
            return
        }

        if probe.fileSystem.isReadOnlySupported {
            let legacyVol = LegacyFSVolume(
                volumeID: volumeID,
                volumeName: volumeName,
                resource: blockResource
            )
            guard legacyVol.isMounted else {
                reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "Failed to load \(probe.fileSystem.displayName) volume"]))
                return
            }
            registerVolume(.legacy(legacyVol), for: blockResource)
            reply(legacyVol, nil)
            return
        }

        let volume = Ext4FSVolume(
            volumeID: volumeID,
            volumeName: volumeName,
            resource: blockResource,
            readOnly: readOnly
        )
        guard volume.isMounted else {
            reply(nil, NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [NSLocalizedDescriptionKey: "Failed to load \(probe.fileSystem.displayName) volume"]))
            return
        }

        registerVolume(.ext4(volume), for: blockResource)
        reply(volume, nil)
    }

    public func unloadResource(
        resource: FSResource,
        options: FSTaskOptions,
        replyHandler reply: @escaping @Sendable ((any Error)?) -> Void
    ) {
        guard let key = resourceKey(for: resource) else {
            reply(nil)
            return
        }

        registryLock.lock()
        var matched = volumesByResourceKey.removeValue(forKey: key)
        if matched == nil {
            // Fallback check against legacy single-slot properties if set directly.
            if let v = activeVolume, v.blockResource?.bsdName == key {
                matched = .ext4(v)
            } else if let v = activeCowVolume, v.blockResource?.bsdName == key {
                matched = .cow(v)
            } else if let v = activeLegacyVolume, v.blockResource?.bsdName == key {
                matched = .legacy(v)
            } else if let v = activeAppleVolume, v.blockResource?.bsdName == key {
                matched = .apple(v)
            }
        }
        if let matched {
            switch matched {
            case .ext4(let v):
                if activeVolume === v { activeVolume = nil }
            case .cow(let v):
                if activeCowVolume === v { activeCowVolume = nil }
            case .legacy(let v):
                if activeLegacyVolume === v { activeLegacyVolume = nil }
            case .apple(let v):
                if activeAppleVolume === v { activeAppleVolume = nil }
            }
        }
        registryLock.unlock()

        if let matched {
            matched.unmount {
                reply(nil)
            }
        } else {
            reply(nil)
        }
    }
}
#endif
