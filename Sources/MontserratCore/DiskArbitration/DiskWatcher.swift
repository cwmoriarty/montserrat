import Foundation
#if canImport(DiskArbitration)
import DiskArbitration
#endif

public final class DiskWatcher: @unchecked Sendable {
    public typealias DiskEventCallback = @Sendable (String, DiskEvent) -> Void

    public enum DiskEvent: Sendable {
        case appeared
        case disappeared
        case changed
    }

    private var session: DASession?
    private var scheduledRunLoop: CFRunLoop?
    private var callback: DiskEventCallback?
    private let lock = NSLock()

    public init() {}

    public func start(onEvent: @escaping DiskEventCallback) {
        #if canImport(DiskArbitration)
        lock.lock()
        defer { lock.unlock() }
        self.callback = onEvent
        guard let session = DASessionCreate(kCFAllocatorDefault),
              let runLoop = CFRunLoopGetCurrent() else { return }
        self.session = session
        self.scheduledRunLoop = runLoop

        let context = Unmanaged.passUnretained(self).toOpaque()

        let appearedCallback: DADiskAppearedCallback = { disk, ctx in
            guard let ctx = ctx else { return }
            let watcher = Unmanaged<DiskWatcher>.fromOpaque(ctx).takeUnretainedValue()
            if let bsdName = DADiskGetBSDName(disk) {
                let name = String(cString: bsdName)
                watcher.callback?(name, .appeared)
            }
        }

        let disappearedCallback: DADiskDisappearedCallback = { disk, ctx in
            guard let ctx = ctx else { return }
            let watcher = Unmanaged<DiskWatcher>.fromOpaque(ctx).takeUnretainedValue()
            if let bsdName = DADiskGetBSDName(disk) {
                let name = String(cString: bsdName)
                watcher.callback?(name, .disappeared)
            }
        }

        DARegisterDiskAppearedCallback(session, nil, appearedCallback, context)
        DARegisterDiskDisappearedCallback(session, nil, disappearedCallback, context)
        DASessionScheduleWithRunLoop(session, runLoop, CFRunLoopMode.defaultMode.rawValue)
        #endif
    }

    public func stop() {
        #if canImport(DiskArbitration)
        lock.lock()
        defer { lock.unlock() }
        if let session = session {
            if let runLoop = scheduledRunLoop ?? CFRunLoopGetCurrent() {
                DASessionUnscheduleFromRunLoop(session, runLoop, CFRunLoopMode.defaultMode.rawValue)
            }
            self.session = nil
            self.scheduledRunLoop = nil
        }
        self.callback = nil
        #endif
    }

    deinit {
        stop()
    }
}
