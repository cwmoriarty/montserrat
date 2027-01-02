import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(IOKit)
import IOKit
import IOKit.pwr_mgt
#endif

public final class SyncManager: @unchecked Sendable {
    public static let shared = SyncManager()

    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.cwmoriarty.montserrat.sync", qos: .utility)
    private let powerQueue = DispatchQueue(label: "com.cwmoriarty.montserrat.power", qos: .utility)
    private let powerQueueKey = DispatchSpecificKey<UInt8>()
    private var isRunning = false
    internal var barrierSyncHook: (() -> Void)?
    internal var periodicSyncHook: (() -> Void)?
    internal var activeRWMountPointsProvider: (() -> [String])?

    #if canImport(IOKit)
    // IOKit system power message constants (defined as C macros in <IOKit/IOMessage.h>)
    internal static let messageCanSystemSleep: UInt32 = 0xE000_0270
    internal static let messageSystemWillSleep: UInt32 = 0xE000_0280
    internal static let messageSystemHasPoweredOn: UInt32 = 0xE000_0300

    private var rootPowerDomain: io_connect_t = 0
    private var powerNotificationPort: IONotificationPortRef?
    private var powerNotifier: io_object_t = 0
    #endif

    public init() {
        powerQueue.setSpecific(key: powerQueueKey, value: 1)
        powerQueue.async { [weak self] in
            self?.registerPowerNotificationsLocked()
        }
    }

    deinit {
        timer?.cancel()
        timer = nil
        #if canImport(IOKit)
        if DispatchQueue.getSpecific(key: powerQueueKey) != nil {
            deregisterPowerNotificationsLocked()
        } else {
            powerQueue.sync {
                deregisterPowerNotificationsLocked()
            }
        }
        #endif
    }

    /// Starts periodic background flushing (default every 15 seconds) and ensures IOKit sleep hooks are registered.
    public func start(intervalSeconds: Double = 15.0) {
        powerQueue.async { [weak self] in
            self?.registerPowerNotificationsLocked()
        }

        queue.async { [weak self] in
            guard let self = self, !self.isRunning else { return }
            self.isRunning = true

            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + intervalSeconds, repeating: intervalSeconds, leeway: .seconds(5))
            t.setEventHandler { [weak self] in
                self?.performPeriodicSync()
            }
            t.resume()
            self.timer = t
        }
    }

    /// Stops periodic flushing and cleanly deregisters IOKit system power notifications.
    public func stop() {
        queue.async { [weak self] in
            guard let self = self else { return }
            self.isRunning = false
            self.timer?.cancel()
            self.timer = nil
        }

        if DispatchQueue.getSpecific(key: powerQueueKey) != nil {
            #if canImport(IOKit)
            self.deregisterPowerNotificationsLocked()
            #endif
        } else {
            powerQueue.sync {
                #if canImport(IOKit)
                self.deregisterPowerNotificationsLocked()
                #endif
            }
        }
    }

    /// Returns currently mounted Montserrat read-write mount points with zero kernel syscalls when idle.
    private func activeReadWriteMountPoints() -> [String] {
        if let provider = activeRWMountPointsProvider {
            return provider()
        }
        let recorded = MountManager.shared.allRecordedMounts()
        let rwCandidates = recorded.filter { !$0.readOnly }
        guard !rwCandidates.isEmpty else { return [] }
        let sysMounts = Set(MountTable.entries().map { MountTable.canonicalPath($0.on) })
        return rwCandidates
            .filter { sysMounts.contains(MountTable.canonicalPath($0.mountPoint)) }
            .map(\.mountPoint)
    }

    /// Flushes dirty buffers ONLY when at least one Montserrat read-write mount is active.
    /// Completely avoids waking the SSD or running global `sync()` when idle.
    public func performPeriodicSync() {
        let rwMounts = activeReadWriteMountPoints()
        guard !rwMounts.isEmpty else { return }
        if let hook = periodicSyncHook {
            hook()
            return
        }
        #if canImport(Darwin)
        Darwin.sync()
        for mountPoint in rwMounts {
            flushBarrier(mountPoint: mountPoint)
        }
        #endif
    }

    /// Flushes dirty filesystem buffers and commits hardware barriers via F_FULLFSYNC
    public func performFullBarrierSync() {
        if let hook = barrierSyncHook {
            hook()
            return
        }
        let rwMounts = activeReadWriteMountPoints()
        guard !rwMounts.isEmpty else { return }
        #if canImport(Darwin)
        Darwin.sync()
        for mountPoint in rwMounts {
            flushBarrier(mountPoint: mountPoint)
        }
        #endif
    }

    /// Commits dirty buffers and forces on-disk flash barrier for a specific mountpoint
    public func flushBarrier(mountPoint: String) {
        #if canImport(Darwin)
        let fd = Darwin.open(mountPoint, O_RDONLY)
        if fd >= 0 {
            _ = Darwin.fcntl(fd, F_FULLFSYNC)
            Darwin.close(fd)
        }
        #endif
    }

    #if canImport(IOKit)
    private func registerPowerNotificationsLocked() {
        guard rootPowerDomain == 0 else { return }

        var port: IONotificationPortRef?
        var notifier: io_object_t = 0
        let refcon = Unmanaged.passUnretained(self).toOpaque()

        let callback: IOServiceInterestCallback = { refcon, _, messageType, messageArgument in
            guard let refcon = refcon else { return }
            let manager = Unmanaged<SyncManager>.fromOpaque(refcon).takeUnretainedValue()
            manager.handlePowerMessage(messageType: messageType, messageArgument: messageArgument)
        }

        let domain = IORegisterForSystemPower(refcon, &port, callback, &notifier)
        guard domain != 0, let notificationPort = port else {
            if let port = port {
                IONotificationPortDestroy(port)
            }
            if domain != 0 {
                IOServiceClose(domain)
            }
            return
        }

        IONotificationPortSetDispatchQueue(notificationPort, powerQueue)
        self.rootPowerDomain = domain
        self.powerNotificationPort = notificationPort
        self.powerNotifier = notifier
    }

    private func deregisterPowerNotificationsLocked() {
        if let port = powerNotificationPort {
            IONotificationPortSetDispatchQueue(port, nil)
        }
        if powerNotifier != 0 {
            IODeregisterForSystemPower(&powerNotifier)
            powerNotifier = 0
        }
        if let port = powerNotificationPort {
            IONotificationPortDestroy(port)
            powerNotificationPort = nil
        }
        if rootPowerDomain != 0 {
            IOServiceClose(rootPowerDomain)
            rootPowerDomain = 0
        }
    }

    internal func handlePowerMessage(messageType: natural_t, messageArgument: UnsafeMutableRawPointer?) {
        switch messageType {
        case Self.messageCanSystemSleep:
            // Acknowledge idle sleep query without stalling; performFullBarrierSync runs once on messageSystemWillSleep.
            if rootPowerDomain != 0 {
                IOAllowPowerChange(rootPowerDomain, Int(bitPattern: messageArgument))
            }
        case Self.messageSystemWillSleep:
            performFullBarrierSync()
            if rootPowerDomain != 0 {
                IOAllowPowerChange(rootPowerDomain, Int(bitPattern: messageArgument))
            }
        case Self.messageSystemHasPoweredOn:
            performPeriodicSync()
        default:
            break
        }
    }
    #endif
}
