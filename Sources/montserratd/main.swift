import Foundation
import MontserratCore
#if canImport(Darwin)
import Darwin
#endif

final class MontserratDaemon: @unchecked Sendable {
    private let watcher = DiskWatcher()
    private let mountManager = MountManager.shared
    private let workerQueue = DispatchQueue(label: "com.cwmoriarty.montserratd.worker", qos: .utility)
    private var pendingAppeared: Set<String> = []
    private var debounceWorkItem: DispatchWorkItem?
    private var isRunning = false
    private var signalSources: [DispatchSourceSignal] = []

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())

        if args.contains("--version") || args.contains("-V") {
            let version = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.7.2"
            print("montserratd version \(version)")
            exit(0)
        }

        if args.contains("--install") {
            do {
                let binPath = CommandLine.arguments[0]
                try PrivilegeManager.installDaemon(daemonExecutablePath: binPath)
                print("Successfully installed and started com.cwmoriarty.montserratd")
                exit(0)
            } catch {
                fputs("Failed to install daemon: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }

        if args.contains("--uninstall") {
            do {
                try PrivilegeManager.uninstallDaemon()
                print("Successfully uninstalled com.cwmoriarty.montserratd")
                exit(0)
            } catch {
                fputs("Failed to uninstall daemon: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }

        if args.contains("--status") {
            let loaded = PrivilegeManager.isDaemonLoaded()
            print("Daemon loaded: \(loaded ? "YES" : "NO")")
            exit(0)
        }

        print("Starting montserratd auto-mount background daemon...")
        let daemon = MontserratDaemon()
        daemon.start()
    }

    func start() {
        isRunning = true
        SyncManager.shared.start()

        // Reconcile any stale mount entries from previous runs and scan connected disks asynchronously
        workerQueue.async {
            self.mountManager.reconcileActiveMounts()
            self.scanAndMountExistingDisks()
        }

        // Start listening to live DiskArbitration events without blocking the RunLoop
        watcher.start { bsdName, event in
            self.workerQueue.async {
                switch event {
                case .appeared:
                    self.handleDiskAppeared(bsdName: bsdName)
                case .disappeared:
                    self.handleDiskDisappeared(bsdName: bsdName)
                case .changed:
                    self.mountManager.reconcileActiveMounts()
                }
            }
        }

        // Periodic timer to reconcile external unmounts/ejects every 5 seconds
        Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { _ in
            self.workerQueue.async {
                self.mountManager.reconcileActiveMounts()
            }
        }

        // Periodic log rotation check every hour
        rotateLogsIfNeeded()
        Timer.scheduledTimer(withTimeInterval: 3600.0, repeats: true) { _ in
            self.rotateLogsIfNeeded()
        }

        installSignalHandlers()

        print("montserratd is actively monitoring external disks. Running runloop...")
        RunLoop.current.run()
    }

    private func installSignalHandlers() {
        #if canImport(Darwin)
        let signalsToHandle: [Int32] = [SIGTERM, SIGINT]
        for sig in signalsToHandle {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: DispatchQueue.global(qos: .userInitiated))
            source.setEventHandler { [weak self] in
                self?.shutdown(signalNumber: sig)
            }
            source.resume()
            signalSources.append(source)
        }
        #endif
    }

    private func shutdown(signalNumber: Int32) {
        guard isRunning else { exit(0) }
        isRunning = false
        print("[montserratd] Received signal \(signalNumber); flushing buffers and unmounting managed volumes...")
        watcher.stop()
        SyncManager.shared.performFullBarrierSync()
        SyncManager.shared.stop()

        for rec in mountManager.activeMounts() {
            do {
                try mountManager.unmount(target: rec.mountPoint)
                print("[montserratd] Unmounted \(rec.mountPoint)")
            } catch {
                fputs("[montserratd] Failed to unmount \(rec.mountPoint): \(error.localizedDescription)\n", stderr)
            }
        }
        exit(0)
    }

    private func scanAndMountExistingDisks() {
        print("[montserratd] Scanning connected external disks...")
        let disks = DiskProbe.listDisks(includeInternal: false)
        print("[montserratd] Found \(disks.count) external disk(s)")
        for disk in disks {
            print("[montserratd] Disk \(disk.bsdName): \(disk.volumes.count) volume(s)")
            for vol in disk.volumes {
                tryMountVolume(vol)
            }
        }
    }

    private func handleDiskAppeared(bsdName: String) {
        print("[montserratd] Device appearance notification: \(bsdName)")
        pendingAppeared.insert(DiskProbe.cleanBSDName(bsdName))
        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            let batch = self.pendingAppeared
            self.pendingAppeared.removeAll()
            var mountedBSDs = Set<String>()
            for name in batch.sorted() {
                if let disk = DiskProbe.inspectDisk(bsdName: name) {
                    print("[montserratd] Inspected disk \(name) with \(disk.volumes.count) volume(s)")
                    for vol in disk.volumes where mountedBSDs.insert(vol.bsdName).inserted {
                        self.tryMountVolume(vol)
                    }
                } else if let vol = DiskProbe.inspectVolume(bsdName: name),
                          mountedBSDs.insert(vol.bsdName).inserted {
                    self.tryMountVolume(vol)
                }
            }
        }
        debounceWorkItem = item
        workerQueue.asyncAfter(deadline: .now() + 0.15, execute: item)
    }

    private func tryMountVolume(_ vol: VolumeInfo) {
        print("[montserratd] Checking volume: \(vol.bsdName), filesystem: \(vol.fileSystem.kind.displayName), isMounted: \(vol.isMounted)")
        guard vol.fileSystem.kind.isMountableByMontserrat else {
            return
        }

        guard !vol.isMounted && !mountManager.isTargetMounted("/dev/\(vol.bsdName)") else {
            return
        }

        // Fail-closed safety policy validation
        let devPath = "/dev/\(vol.bsdName)"
        do {
            _ = try SafetyPolicy.validateBlockDevice(target: devPath)
        } catch {
            fputs("[montserratd] Safety violation for \(vol.bsdName): \(error.localizedDescription)\n", stderr)
            return
        }

        let readOnly = vol.fileSystem.kind.isReadOnlySupported ||
                       vol.fileSystem.kind.supportsOptInReadWrite ||
                       vol.fileSystem.state == .needsRecovery ||
                       vol.fileSystem.state == .needsCheck ||
                       vol.fileSystem.state == .backupSuperblockRecoverable

        let req = MountRequest(
            target: devPath,
            readOnly: readOnly,
            allowUnclean: false,
            autoRepair: false
        )

        do {
            print("[montserratd] Auto-mounting \(devPath) (\(vol.fileSystem.kind.displayName), \(readOnly ? "RO" : "RW"))...")
            let record = try mountManager.mount(req)
            print("[montserratd] Successfully auto-mounted \(devPath) at \(record.mountPoint)")
            NotificationManager.shared.post(
                event: .volumeMounted(
                    volume: vol.bsdName,
                    fsKind: vol.fileSystem.kind.displayName,
                    mountPoint: record.mountPoint
                )
            )
        } catch {
            fputs("[montserratd] Auto-mount failed for \(devPath): \(error.localizedDescription)\n", stderr)
            NotificationManager.shared.post(
                event: .mountFailed(volume: vol.bsdName, error: error.localizedDescription)
            )
        }
    }

    private func handleDiskDisappeared(bsdName: String) {
        print("[montserratd] Disk disappeared: \(bsdName). Cleaning up active mounts and orphaned processes...")
        mountManager.handleDeviceDisappeared(bsdName: bsdName)
        mountManager.reconcileActiveMounts()
        NotificationManager.shared.post(event: .volumeUnmounted(volume: bsdName))
    }

    private func rotateLogsIfNeeded() {
        let maxBytes: UInt64 = 10 * 1024 * 1024
        let logPaths = ["/var/log/montserratd.log", "/var/log/montserratd.err.log"]
        let fm = FileManager.default
        for path in logPaths {
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let size = attrs[.size] as? UInt64,
                  size > maxBytes else {
                continue
            }
            let backupPath = "\(path).1"
            _ = try? fm.removeItem(atPath: backupPath)
            _ = try? fm.copyItem(atPath: path, toPath: backupPath)
            #if canImport(Darwin)
            let fd = Darwin.open(path, O_WRONLY | O_TRUNC)
            if fd >= 0 { Darwin.close(fd) }
            #else
            try? Data().write(to: URL(fileURLWithPath: path))
            #endif
        }
    }
}

MontserratDaemon.main()
