import SwiftUI
import AppKit
import ServiceManagement
import MontserratCore
#if canImport(Darwin)
import Darwin
#endif

public struct LogEntry: Identifiable, Sendable {
    public let id = UUID()
    public let text: String

    public init(_ text: String) {
        self.text = text
    }
}

public struct MountedVolumeStats: Sendable, Equatable {
    public let mountPoint: String
    public let totalBytes: UInt64
    public let availableBytes: UInt64
    public let engine: String?
    public let readOnly: Bool

    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        let used = totalBytes > availableBytes ? (totalBytes - availableBytes) : 0
        return min(max(Double(used) / Double(totalBytes), 0.0), 1.0)
    }

    public var engineBadge: String? {
        guard let engine, !engine.isEmpty else { return nil }
        let lower = engine.lowercased()
        if lower == "fskit" { return "FSKit" }
        return "FUSE-T"
    }
}

@MainActor
public final class AppModel: ObservableObject {
    @Published public var disks: [DiskInfo] = []
    @Published public var activeMounts: [MountRecord] = []
    @Published public var autoMountEnabled: Bool = false
    @Published public var useFakeroot: Bool = false
    @Published public var revealInFinderOnMount: Bool = true
    @Published public var launchAtLoginEnabled: Bool = false
    @Published public var launchAtLoginStatus: SMAppService.Status = .notRegistered
    @Published public var hasLegacyDaemon: Bool = false
    @Published public var fskitStatus: EngineRegistry.FSKitExtensionStatus? = nil
    @Published public var fuseTInstalled: Bool = true
    @Published public var availableUpdate: ReleaseUpdate? = nil
    @Published public var testDiskNGPath: String? = nil
    @Published public var photoRecNGPath: String? = nil
    @Published public var containerSessions: [UnlockedContainerSession] = []
    @Published public var volumeStatsByMountPoint: [String: MountedVolumeStats] = [:]
    @Published public var pendingLUKSFileTarget: String? = nil
    @Published public var busyTargets: Set<String> = []
    @Published public var selectedDiskForRepair: String? = nil
    @Published public var statusMessage: String = "Ready"
    @Published public var lastError: String? = nil
    @Published public var isRefreshing: Bool = false
    @Published public var logs: [LogEntry] = []

    private let watcher = DiskWatcher()
    private let mountManager = MountManager.shared
    private var refreshGeneration: UInt64 = 0
    private var pendingRefreshCompletions: [@MainActor () -> Void] = []
    private var watcherDebounceTask: Task<Void, Never>?
    private var pendingAppearedBSDNames: [String] = []

    public var appVersion: String {
        MontserratVersion.runtimeVersion
    }

    public init() {
        let revealKey = "montserrat.revealInFinderOnMount"
        if UserDefaults.standard.object(forKey: revealKey) != nil {
            self.revealInFinderOnMount = UserDefaults.standard.bool(forKey: revealKey)
        }
        NotificationManager.shared.requestAuthorization()
        SyncManager.shared.start()
        Task.detached {
            _ = EngineRegistry.registerFSKitExtensionIfNeeded()
            await MainActor.run { [weak self] in
                self?.refresh()
            }
        }
        startWatcher()
        checkForUpdates()
    }

    public func setRevealInFinderOnMount(_ enabled: Bool) {
        revealInFinderOnMount = enabled
        UserDefaults.standard.set(enabled, forKey: "montserrat.revealInFinderOnMount")
    }

    public func checkForUpdates(force: Bool = false) {
        let current = appVersion
        Task.detached {
            let update = await UpdateChecker.checkForUpdates(currentVersion: current, force: force)
            await MainActor.run { [weak self] in
                self?.availableUpdate = update
            }
        }
    }

    public func openUpdateReleasePage() {
        guard let url = availableUpdate?.releaseURL else { return }
        NSWorkspace.shared.open(url)
    }

    public func clearError() {
        lastError = nil
    }

    public func isBusy(_ target: String) -> Bool {
        let clean = DiskProbe.cleanBSDName(target)
        return busyTargets.contains(target) || busyTargets.contains(clean) || busyTargets.contains("/dev/\(clean)")
    }

    private func beginBusy(_ target: String) -> Bool {
        let key = DiskProbe.cleanBSDName(target)
        if busyTargets.contains(key) || busyTargets.contains(target) {
            return false
        }
        busyTargets.insert(key)
        busyTargets.insert(target)
        return true
    }

    private func endBusy(_ target: String) {
        let key = DiskProbe.cleanBSDName(target)
        busyTargets.remove(key)
        busyTargets.remove(target)
    }

    public func openFSKitSettings() {
        _ = EngineRegistry.registerFSKitExtensionIfNeeded()
        if EngineRegistry.openFileSystemExtensionsSettings() {
            return
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    public func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    public func openFuseTDownload() {
        if let url = URL(string: "https://www.fuse-t.org/") {
            NSWorkspace.shared.open(url)
        }
    }

    public func copyFuseTInstallCommand() {
        let cmd = "brew install --cask macos-fuse-t/homebrew-cask/fuse-t"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(cmd, forType: .string)
        statusMessage = "Copied FUSE-T install command"
        log("Copied to clipboard: \(cmd)")
    }

    public func copyDiagnosticsToClipboard() {
        let recentLogs = logs.map(\.text)
        statusMessage = "Collecting diagnostics..."
        Task.detached {
            let report = SystemDoctor.run().formattedPlainText()
            let logSection = recentLogs.isEmpty
                ? ""
                : "\n\nRecent Activity:\n" + recentLogs.suffix(30).joined(separator: "\n")
            let fullText = report + logSection
            await MainActor.run {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(fullText, forType: .string)
                self.statusMessage = "Diagnostics copied"
                self.log("Copied system diagnostics to clipboard")
            }
        }
    }

    public func clearLogs() {
        logs.removeAll()
    }

    public func setLaunchAtLogin(_ enabled: Bool) {
        lastError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            let status = SMAppService.mainApp.status
            launchAtLoginStatus = status
            launchAtLoginEnabled = (status == .enabled)
            if status == .requiresApproval {
                statusMessage = "Approve Montserrat in Login Items"
                log("Login item registered; waiting for approval in System Settings")
                SMAppService.openSystemSettingsLoginItems()
            } else {
                statusMessage = launchAtLoginEnabled ? "Launch at login enabled" : "Launch at login disabled"
                log(statusMessage)
            }
        } catch {
            let status = SMAppService.mainApp.status
            launchAtLoginStatus = status
            launchAtLoginEnabled = (status == .enabled)
            lastError = "Could not update Login Item: \(error.localizedDescription)"
            log(lastError!)
        }
    }

    private nonisolated static func collectVolumeStats(
        disks: [DiskInfo],
        activeMounts: [MountRecord]
    ) -> [String: MountedVolumeStats] {
        var recordByCanonMount: [String: MountRecord] = [:]
        for rec in activeMounts {
            recordByCanonMount[MountTable.canonicalPath(rec.mountPoint)] = rec
        }
        var mountPoints: [String] = []
        var seen = Set<String>()
        for rec in activeMounts {
            if seen.insert(rec.mountPoint).inserted {
                mountPoints.append(rec.mountPoint)
            }
        }
        for disk in disks {
            for vol in disk.volumes {
                if let mnt = vol.effectiveMountPoint, seen.insert(mnt).inserted {
                    mountPoints.append(mnt)
                }
            }
        }

        var result: [String: MountedVolumeStats] = [:]
        #if canImport(Darwin)
        for mnt in mountPoints {
            var s = statfs()
            guard statfs(mnt, &s) == 0 else { continue }
            let bsize = UInt64(s.f_bsize)
            let total = bsize &* UInt64(s.f_blocks)
            let avail = bsize &* UInt64(s.f_bavail)
            let rec = recordByCanonMount[MountTable.canonicalPath(mnt)]
            let isRO = rec?.readOnly ?? ((UInt32(s.f_flags) & UInt32(MNT_RDONLY)) != 0)
            result[mnt] = MountedVolumeStats(
                mountPoint: mnt,
                totalBytes: total,
                availableBytes: avail,
                engine: rec?.engine,
                readOnly: isRO
            )
        }
        #endif
        return result
    }

    public func refresh(onComplete: (@MainActor () -> Void)? = nil) {
        if let onComplete {
            pendingRefreshCompletions.append(onComplete)
        }
        refreshGeneration &+= 1
        let generation = refreshGeneration
        isRefreshing = true
        let mountManager = self.mountManager

        Task.detached {
            let disks = DiskProbe.listDisks(includeInternal: false)
            let activeMounts = mountManager.activeMounts()
            let volumeStats = Self.collectVolumeStats(disks: disks, activeMounts: activeMounts)
            let containerSessions = ContainerManager.shared.activeSessions()
            let hasLegacyDaemon = PrivilegeManager.hasLegacyDaemonInstalled()
            let loginStatus = SMAppService.mainApp.status
            let fskitStatus = EngineRegistry.inspectFSKitExtensionStatus()
            let fuseTInstalled = EngineRegistry.isFuseTInstalled()
            let testDiskNGPath = EngineRegistry.findBinary("testdisk-ng", requireRootOwned: false)
            let photoRecNGPath = EngineRegistry.findBinary("photorec-ng", requireRootOwned: false)

            await MainActor.run { [weak self] in
                guard let self = self, self.refreshGeneration == generation else { return }
                self.disks = disks
                self.activeMounts = activeMounts
                self.volumeStatsByMountPoint = volumeStats
                self.containerSessions = containerSessions
                self.launchAtLoginStatus = loginStatus
                self.launchAtLoginEnabled = (loginStatus == .enabled)
                self.hasLegacyDaemon = hasLegacyDaemon
                self.fskitStatus = fskitStatus
                self.fuseTInstalled = fuseTInstalled
                self.testDiskNGPath = testDiskNGPath
                self.photoRecNGPath = photoRecNGPath
                self.isRefreshing = false
                let completions = self.pendingRefreshCompletions
                self.pendingRefreshCompletions.removeAll()
                for completion in completions {
                    completion()
                }
            }
        }
    }

    private func startWatcher() {
        watcher.start { [weak self] bsdName, event in
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                self.log("Disk event: \(bsdName) -> \(event)")
                if event == .appeared {
                    if !self.pendingAppearedBSDNames.contains(bsdName) {
                        self.pendingAppearedBSDNames.append(bsdName)
                    }
                }
                self.watcherDebounceTask?.cancel()
                self.watcherDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 250_000_000)
                    guard !Task.isCancelled, let self = self else { return }
                    let appeared = self.pendingAppearedBSDNames
                    self.pendingAppearedBSDNames.removeAll()
                    self.refresh { [weak self] in
                        guard let self = self else { return }
                        if self.autoMountEnabled {
                            for name in appeared {
                                self.autoMountNewDevice(bsdName: name)
                            }
                        }
                    }
                }
            }
        }
    }

    private func autoMountNewDevice(bsdName: String) {
        let cleanBsd = DiskProbe.cleanBSDName(bsdName)
        let targetDisks = disks.filter {
            $0.bsdName == cleanBsd || $0.volumes.contains(where: { $0.bsdName == cleanBsd })
        }
        for disk in targetDisks {
            for vol in disk.volumes where vol.fileSystem.kind.isMountableByMontserrat && !vol.isMounted {
                let needsRO = vol.fileSystem.kind.isReadOnlySupported ||
                              vol.fileSystem.state == .needsRecovery ||
                              vol.fileSystem.state == .needsCheck ||
                              vol.fileSystem.state == .backupSuperblockRecoverable
                mount(target: "/dev/\(vol.bsdName)", readOnly: needsRO, revealInFinder: false)
            }
        }
    }

    private nonisolated static func requiresElevation(for target: String, writeAccess: Bool) -> Bool {
        if PrivilegeManager.isRoot {
            return false
        }
        #if canImport(Darwin)
        let normalized = DiskProbe.normalizeTargetPath(target)
        let mode: Int32 = writeAccess ? (R_OK | W_OK) : R_OK
        return Darwin.access(normalized, mode) != 0
        #else
        return false
        #endif
    }

    private nonisolated static func resolvePrivilegedCLIPath() throws -> String {
        if let cliPath = EngineRegistry.findBinary("montserrat", requireRootOwned: false, requireElevatedSafe: true) {
            return cliPath
        }
        throw MontserratError.engineNotFound("montserrat (trusted install path required for administrator elevation)")
    }

    private nonisolated static func combinedCLIOutput(_ res: CommandResult) -> String {
        let parts = [res.stdout, res.stderr]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return parts.joined(separator: "\n")
    }

    private nonisolated static func parseMountedPath(from stdout: String) -> String? {
        for line in stdout.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("Successfully mounted at:") {
                let value = trimmed.dropFirst("Successfully mounted at:".count).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    private nonisolated static func runPrivilegedCLI(arguments: [String], stdinContent: String? = nil) throws -> CommandResult {
        let cliPath = try resolvePrivilegedCLIPath()
        let baseCommand = ([cliPath] + arguments)
            .map { PrivilegeManager.escapeShellArgument($0) }
            .joined(separator: " ")

        guard let stdinContent else {
            let res = try PrivilegeManager.runPrivileged(command: baseCommand)
            guard res.isSuccess else {
                throw MontserratError.commandFailed("montserrat \(arguments.first ?? "")", exitCode: res.exitCode, output: combinedCLIOutput(res))
            }
            return res
        }

        // Never pass secrets on command-line argv: write to an exclusive 0600 temp file,
        // redirect into stdin, and wipe + unlink immediately after execution.
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("montserrat_secret_\(UUID().uuidString)")
        let payload = Data(stdinContent.utf8)
        #if canImport(Darwin)
        let fd = Darwin.open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
        guard fd >= 0 else {
            throw MontserratError.commandFailed("montserrat \(arguments.first ?? "")", exitCode: 1, output: "Unable to create secure temporary stdin file.")
        }
        defer {
            // Overwrite with zeros before unlinking
            if let wipeFd = Optional(Darwin.open(tempURL.path, O_WRONLY)), wipeFd >= 0 {
                let zeros = [UInt8](repeating: 0, count: max(payload.count, 64))
                _ = zeros.withUnsafeBytes { raw in
                    Darwin.pwrite(wipeFd, raw.baseAddress, raw.count, 0)
                }
                Darwin.fsync(wipeFd)
                Darwin.close(wipeFd)
            }
            Darwin.unlink(tempURL.path)
        }
        let wroteOK: Bool = payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return payload.isEmpty }
            var total = 0
            while total < raw.count {
                let n = Darwin.write(fd, base.advanced(by: total), raw.count - total)
                if n <= 0 { return false }
                total += n
            }
            return true
        }
        Darwin.close(fd)
        guard wroteOK else {
            throw MontserratError.commandFailed("montserrat \(arguments.first ?? "")", exitCode: 1, output: "Unable to write secure temporary stdin file.")
        }
        #else
        try payload.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        #endif

        let command = "\(baseCommand) < \(PrivilegeManager.escapeShellArgument(tempURL.path))"
        let res = try PrivilegeManager.runPrivileged(command: command)
        guard res.isSuccess else {
            throw MontserratError.commandFailed("montserrat \(arguments.first ?? "")", exitCode: res.exitCode, output: combinedCLIOutput(res))
        }
        return res
    }

    public func mount(target: String, readOnly: Bool = false, revealInFinder: Bool? = nil) {
        guard beginBusy(target) else { return }
        let fakeroot = useFakeroot
        let shouldReveal = revealInFinder ?? revealInFinderOnMount
        lastError = nil
        log("Mounting \(target) (RO: \(readOnly), fakeroot: \(fakeroot))...")
        statusMessage = "Mounting \(target)..."
        Task.detached {
            do {
                if Self.requiresElevation(for: target, writeAccess: !readOnly) {
                    var args = ["mount", target]
                    if readOnly {
                        args.append("--read-only")
                    }
                    if fakeroot { args.append("--fakeroot") }
                    let res = try Self.runPrivilegedCLI(arguments: args)
                    let mountedPath = Self.parseMountedPath(from: res.stdout) ?? "/Volumes"
                    await MainActor.run {
                        self.endBusy(target)
                        self.log("Mounted \(target) at \(mountedPath)")
                        self.statusMessage = "Mounted at \(mountedPath)"
                        NotificationManager.shared.post(
                            event: .volumeMounted(volume: target, fsKind: "Montserrat", mountPoint: mountedPath)
                        )
                        if shouldReveal && mountedPath != "/Volumes" {
                            self.openMountPoint(mountedPath)
                        }
                        self.refresh()
                    }
                    return
                }

                let req = MountRequest(
                    target: target,
                    readOnly: readOnly,
                    fakeroot: fakeroot
                )
                let rec = try MountManager.shared.mount(req)
                await MainActor.run {
                    self.endBusy(target)
                    self.log("Mounted \(rec.source) at \(rec.mountPoint)")
                    self.statusMessage = "Mounted at \(rec.mountPoint)"
                    NotificationManager.shared.post(
                        event: .volumeMounted(
                            volume: rec.source,
                            fsKind: rec.fileSystem.displayName,
                            mountPoint: rec.mountPoint
                        )
                    )
                    if shouldReveal {
                        self.openMountPoint(rec.mountPoint)
                    }
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.endBusy(target)
                    self.log("Mount failed: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "Mount failed"
                    NotificationManager.shared.post(
                        event: .mountFailed(volume: target, error: error.localizedDescription)
                    )
                }
            }
        }
    }

    public func mountZFSPool(targets: [String]) {
        mountMultiDiskPool(targets: targets, poolKind: .zfs)
    }

    public func mountMultiDiskPool(targets: [String], poolKind: FileSystemKind? = nil) {
        let cleanedTargets = targets
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let kindLabel: String
        switch poolKind {
        case .btrfs: kindLabel = "Btrfs"
        case .zfs: kindLabel = "OpenZFS"
        default: kindLabel = "multi-disk"
        }
        guard let primaryTarget = cleanedTargets.first, cleanedTargets.count >= 2 else {
            lastError = "Select at least two partitions to mount a \(kindLabel) pool."
            return
        }

        let extraDevices = Array(cleanedTargets.dropFirst())
        let targetDescriptor = cleanedTargets.joined(separator: ",")
        lastError = nil
        log("Mounting \(kindLabel) pool (\(cleanedTargets.count) devices: \(targetDescriptor))...")
        statusMessage = "Mounting \(kindLabel) pool..."

        Task.detached {
            do {
                let needsElevation = cleanedTargets.contains {
                    Self.requiresElevation(for: $0, writeAccess: false)
                }
                if needsElevation {
                    var args = ["mount", primaryTarget, "--read-only"]
                    for extra in extraDevices {
                        args.append(contentsOf: ["--extra-dev", extra])
                    }
                    let res = try Self.runPrivilegedCLI(arguments: args)
                    let mountedPath = Self.parseMountedPath(from: res.stdout) ?? "/Volumes"
                    await MainActor.run {
                        self.log("Mounted \(kindLabel) pool (\(targetDescriptor)) at \(mountedPath)")
                        self.statusMessage = "Mounted at \(mountedPath)"
                        NotificationManager.shared.post(
                            event: .volumeMounted(volume: targetDescriptor, fsKind: kindLabel, mountPoint: mountedPath)
                        )
                        self.refresh()
                    }
                    return
                }

                let req = MountRequest(
                    target: primaryTarget,
                    extraDevices: extraDevices,
                    readOnly: true
                )
                let rec = try MountManager.shared.mount(req)
                await MainActor.run {
                    self.log("Mounted \(rec.fileSystem.displayName) pool \(rec.source) at \(rec.mountPoint)")
                    self.statusMessage = "Mounted at \(rec.mountPoint)"
                    NotificationManager.shared.post(
                        event: .volumeMounted(
                            volume: rec.source,
                            fsKind: rec.fileSystem.displayName,
                            mountPoint: rec.mountPoint
                        )
                    )
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.log("Pool mount failed: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "Pool mount failed"
                    NotificationManager.shared.post(
                        event: .mountFailed(volume: targetDescriptor, error: error.localizedDescription)
                    )
                }
            }
        }
    }

    public func unmount(target: String) {
        guard beginBusy(target) else { return }
        lastError = nil
        log("Unmounting \(target)...")
        statusMessage = "Unmounting..."
        Task.detached {
            do {
                do {
                    try MountManager.shared.unmount(target: target)
                } catch {
                    if !PrivilegeManager.isRoot {
                        _ = try Self.runPrivilegedCLI(arguments: ["unmount", target])
                    } else {
                        throw error
                    }
                }
                await MainActor.run {
                    self.endBusy(target)
                    self.log("Unmounted \(target)")
                    self.statusMessage = "Unmounted \(target)"
                    NotificationManager.shared.post(event: .volumeUnmounted(volume: target))
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.endBusy(target)
                    self.log("Unmount error: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "Unmount failed"
                }
            }
        }
    }

    public func eject(disk: String) {
        guard beginBusy(disk) else { return }
        lastError = nil
        log("Ejecting \(disk)...")
        statusMessage = "Ejecting..."
        Task.detached {
            do {
                do {
                    try MountManager.shared.eject(target: disk)
                } catch {
                    if !PrivilegeManager.isRoot {
                        _ = try Self.runPrivilegedCLI(arguments: ["eject", disk])
                    } else {
                        throw error
                    }
                }
                await MainActor.run {
                    self.endBusy(disk)
                    self.log("Ejected \(disk)")
                    self.statusMessage = "Ejected \(disk)"
                    NotificationManager.shared.post(event: .volumeUnmounted(volume: disk))
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.endBusy(disk)
                    self.log("Eject error: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "Eject failed"
                }
            }
        }
    }

    public func checkReadOnly(target: String) {
        guard beginBusy(target) else { return }
        lastError = nil
        log("Checking (read-only) \(target)...")
        statusMessage = "Checking..."
        Task.detached {
            do {
                if Self.requiresElevation(for: target, writeAccess: false) {
                    let res = try Self.runPrivilegedCLI(arguments: ["check", target, "--force"])
                    await MainActor.run {
                        self.endBusy(target)
                        self.log(res.stdout)
                        self.statusMessage = "Check completed cleanly"
                        self.refresh()
                    }
                    return
                }

                let result = try DiskRepairTool.repair(target: target, force: true, autoFix: false)
                await MainActor.run {
                    self.endBusy(target)
                    self.log("Check result for \(target): exit code \(result.exitCode)")
                    self.log(result.details)
                    self.statusMessage = result.wasClean ? "Filesystem is clean" : "Check found issues"
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.endBusy(target)
                    self.log("Check error: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "Check failed"
                }
            }
        }
    }

    public func repair(target: String) {
        guard beginBusy(target) else { return }
        lastError = nil
        log("Checking and repairing \(target)...")
        statusMessage = "Repairing..."
        Task.detached {
            do {
                if Self.requiresElevation(for: target, writeAccess: true) {
                    let res = try Self.runPrivilegedCLI(arguments: ["repair", target, "--force"])
                    await MainActor.run {
                        self.endBusy(target)
                        self.log(res.stdout)
                        self.statusMessage = "Repair completed successfully"
                        NotificationManager.shared.post(
                            event: .repairCompleted(volume: target, success: true, details: res.stdout)
                        )
                        self.refresh()
                    }
                    return
                }

                let result = try DiskRepairTool.repair(target: target, force: true, autoFix: true)
                await MainActor.run {
                    self.endBusy(target)
                    self.log("Repair result for \(target): exit code \(result.exitCode)")
                    self.log(result.details)
                    self.statusMessage = result.success ? "Repair completed successfully" : "Repair reported warnings"
                    NotificationManager.shared.post(
                        event: .repairCompleted(
                            volume: target,
                            success: result.success,
                            details: result.details
                        )
                    )
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.endBusy(target)
                    self.log("Repair error: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "Repair failed"
                }
            }
        }
    }

    public func format(target: String, type: FileSystemKind, label: String) {
        guard beginBusy(target) else { return }
        lastError = nil
        log("Formatting \(target) as \(type.displayName)...")
        statusMessage = "Formatting..."
        Task.detached {
            do {
                if Self.requiresElevation(for: target, writeAccess: true) {
                    _ = try Self.runPrivilegedCLI(
                        arguments: ["format", target, "--type", type.rawValue, "--label", label, "--force", "--yes"]
                    )
                    await MainActor.run {
                        self.endBusy(target)
                        self.log("Formatted \(target) successfully")
                        self.statusMessage = "Formatted \(target)"
                        NotificationManager.shared.post(
                            event: .formatCompleted(volume: target, fsKind: type.displayName)
                        )
                        self.refresh()
                    }
                    return
                }

                let opts = FormatOptions(type: type, label: label, force: true)
                _ = try DiskFormatTool.format(target: target, options: opts)
                await MainActor.run {
                    self.endBusy(target)
                    self.log("Formatted \(target) successfully")
                    self.statusMessage = "Formatted \(target)"
                    NotificationManager.shared.post(
                        event: .formatCompleted(volume: target, fsKind: type.displayName)
                    )
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.endBusy(target)
                    self.log("Format error: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "Format failed"
                }
            }
        }
    }

    public func unlockLUKS(target: String, passphrase: String, readOnly: Bool = true) {
        guard beginBusy(target) else { return }
        lastError = nil
        log("Unlocking LUKS container \(target)...")
        statusMessage = "Unlocking LUKS..."
        Task.detached {
            do {
                if Self.requiresElevation(for: target, writeAccess: !readOnly) {
                    var args = ["luks", "unlock", target, "--passphrase-stdin"]
                    if readOnly { args.append("--read-only") }
                    let res = try Self.runPrivilegedCLI(arguments: args, stdinContent: passphrase + "\n")
                    await MainActor.run {
                        self.endBusy(target)
                        let summary = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.log(summary.isEmpty ? "Unlocked \(target) via administrator authorization" : summary)
                        self.statusMessage = "Unlocked \(target)"
                        self.refresh()
                    }
                    return
                }

                let session = try ContainerManager.shared.unlockLUKS(
                    target: target,
                    passphrase: passphrase,
                    readOnly: readOnly,
                    mountInnerVolume: true
                )
                await MainActor.run {
                    self.endBusy(target)
                    let dest = session.mountedVolumePoint ?? session.virtualBlockPath
                    self.log("Unlocked \(target) -> \(dest)")
                    self.statusMessage = "Unlocked \(session.volumeName)"
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.endBusy(target)
                    self.log("LUKS unlock failed: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "LUKS unlock failed"
                }
            }
        }
    }

    public func activateLVM2(target: String, readOnly: Bool = true) {
        guard beginBusy(target) else { return }
        lastError = nil
        log("Activating LVM2 volume group on \(target)...")
        statusMessage = "Activating LVM2..."
        Task.detached {
            do {
                if Self.requiresElevation(for: target, writeAccess: !readOnly) {
                    var args = ["lvm", "activate", target]
                    if readOnly { args.append("--read-only") }
                    let res = try Self.runPrivilegedCLI(arguments: args)
                    await MainActor.run {
                        self.endBusy(target)
                        let summary = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.log(summary.isEmpty ? "Activated LVM2 on \(target) via administrator authorization" : summary)
                        self.statusMessage = "Activated LVM2"
                        self.refresh()
                    }
                    return
                }

                let sessions = try ContainerManager.shared.activateLVM2(
                    target: target,
                    readOnly: readOnly,
                    mountVolumes: true
                )
                await MainActor.run {
                    self.endBusy(target)
                    self.log("Activated \(sessions.count) logical volume(s) from \(target)")
                    self.statusMessage = "Activated \(sessions.count) LV(s)"
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.endBusy(target)
                    self.log("LVM2 activation failed: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "LVM2 activation failed"
                }
            }
        }
    }

    public func assembleRAID(target: String) {
        guard beginBusy(target) else { return }
        lastError = nil
        let currentDisks = self.disks
        log("Inspecting and assembling Linux mdadm RAID array for \(target)...")
        statusMessage = "Assembling RAID..."
        Task.detached {
            do {
                if Self.requiresElevation(for: target, writeAccess: false) {
                    let res = try Self.runPrivilegedCLI(arguments: ["raid", "assemble", target, "--auto-siblings"])
                    await MainActor.run {
                        self.endBusy(target)
                        let summary = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                        self.log(summary.isEmpty ? "Assembled RAID array for \(target) via administrator authorization" : summary)
                        self.statusMessage = "Assembled RAID"
                        self.refresh()
                    }
                    return
                }

                // Auto-collect all visible Linux RAID partitions on external disks that share the same array UUID
                var members = [target]
                if let seedInfo = try? ContainerManager.shared.inspectRAIDMember(target: target), !seedInfo.setUUID.isEmpty {
                    for disk in currentDisks {
                        for vol in disk.volumes where vol.fileSystem.kind == .linuxRaid {
                            let cand = "/dev/\(vol.bsdName)"
                            if cand != target,
                               let candInfo = try? ContainerManager.shared.inspectRAIDMember(target: cand),
                               candInfo.setUUID == seedInfo.setUUID {
                                members.append(cand)
                            }
                        }
                    }
                }
                let memberCount = members.count
                let session = try ContainerManager.shared.assembleRAID(memberPaths: members, mountInnerVolume: true)
                await MainActor.run {
                    self.endBusy(target)
                    let dest = session.mountedVolumePoint ?? session.virtualBlockPath
                    self.log("Assembled \(session.containerKind) (\(session.volumeName)) across \(memberCount) member(s) -> \(dest)")
                    self.statusMessage = "Assembled \(session.containerKind)"
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.endBusy(target)
                    self.log("RAID assembly failed: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "RAID assembly failed"
                }
            }
        }
    }

    public func closeContainer(_ session: UnlockedContainerSession) {
        guard beginBusy(session.id) else { return }
        lastError = nil
        log("Closing \(session.containerKind) session \(session.volumeName)...")
        statusMessage = "Closing \(session.volumeName)..."
        Task.detached {
            do {
                do {
                    try ContainerManager.shared.closeContainer(targetOrID: session.id)
                } catch {
                    if !PrivilegeManager.isRoot {
                        let kindUpper = session.containerKind.uppercased()
                        let closeArgs: [String]
                        if kindUpper.contains("LVM") {
                            closeArgs = ["lvm", "deactivate", session.id]
                        } else if kindUpper.contains("RAID") {
                            closeArgs = ["raid", "stop", session.id]
                        } else {
                            closeArgs = ["luks", "lock", session.id]
                        }
                        _ = try Self.runPrivilegedCLI(arguments: closeArgs)
                    } else {
                        throw error
                    }
                }
                await MainActor.run {
                    self.endBusy(session.id)
                    self.log("Closed \(session.containerKind) session \(session.volumeName)")
                    self.statusMessage = "Closed \(session.volumeName)"
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.endBusy(session.id)
                    self.log("Close session failed: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "Close session failed"
                }
            }
        }
    }

    public func chooseAndMountDiskImage() {
        let panel = NSOpenPanel()
        panel.title = "Select Disk Image or Backup"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        handleIncomingFileURLs([url])
    }

    public func handleIncomingFileURLs(_ urls: [URL]) {
        for url in urls where url.isFileURL {
            mountLocalFileOrBundle(url: url)
        }
    }

    private func mountLocalFileOrBundle(url: URL) {
        let path = url.path
        let ext = url.pathExtension.lowercased()
        let name = url.lastPathComponent
        let isBackupKind = ["sparsebundle", "backupbundle", "sparseimage", "dmg"].contains(ext) ||
                           name == "Backups.backupdb"
        if isBackupKind {
            mountBackupPath(path)
            return
        }

        lastError = nil
        log("Inspecting image \(name)...")
        statusMessage = "Inspecting \(name)..."
        Task.detached {
            let probe = SuperblockProbe.probe(path: path)
            await MainActor.run {
                if let kind = probe?.fileSystem {
                    switch kind {
                    case .luks1, .luks2:
                        self.pendingLUKSFileTarget = path
                        self.statusMessage = "Passphrase required for \(name)"
                        return
                    case .lvm2:
                        self.activateLVM2(target: path, readOnly: true)
                        return
                    case .linuxRaid:
                        self.assembleRAID(target: path)
                        return
                    default:
                        if kind.isMountableByMontserrat {
                            self.mount(target: path, readOnly: kind.isReadOnlySupported)
                            return
                        }
                    }
                }
                self.mountBackupPath(path)
            }
        }
    }

    private func mountBackupPath(_ target: String) {
        lastError = nil
        log("Mounting backup target \(target)...")
        statusMessage = "Mounting backup..."
        Task.detached {
            do {
                let session = try BackupBundleManager.shared.mountBackup(target: target)
                await MainActor.run {
                    let dest = session.mountedVolumePoint ?? session.mapperMountPoint
                    self.log("Mounted backup \(session.volumeName) at \(dest)")
                    if let warn = session.innerMountError {
                        self.lastError = "Unlocked container, but inner mount failed: \(warn)"
                    }
                    self.statusMessage = "Mounted \(session.volumeName)"
                    if self.revealInFinderOnMount {
                        self.openMountPoint(dest)
                    }
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.log("Backup mount failed: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "Backup mount failed"
                }
            }
        }
    }

    public func chooseAndMountBackupBundle() {
        let panel = NSOpenPanel()
        panel.title = "Select Backup Bundle or Disk Image"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        mountBackupPath(url.path)
    }

    public func unmountAll() {
        let key = "__unmount_all__"
        guard beginBusy(key) else { return }
        lastError = nil
        log("Unmounting all active Montserrat volumes...")
        statusMessage = "Unmounting all..."
        Task.detached {
            var errors: [String] = []
            for session in ContainerManager.shared.activeSessions() {
                do {
                    try ContainerManager.shared.closeContainer(targetOrID: session.id)
                } catch {
                    if !PrivilegeManager.isRoot {
                        do {
                            let kindUpper = session.containerKind.uppercased()
                            let closeArgs: [String] = kindUpper.contains("LVM")
                                ? ["lvm", "deactivate", session.id]
                                : (kindUpper.contains("RAID") ? ["raid", "stop", session.id] : ["luks", "lock", session.id])
                            _ = try Self.runPrivilegedCLI(arguments: closeArgs)
                        } catch {
                            errors.append("\(session.volumeName): \(error.localizedDescription)")
                        }
                    } else {
                        errors.append("\(session.volumeName): \(error.localizedDescription)")
                    }
                }
            }
            for rec in MountManager.shared.activeMounts() {
                do {
                    try MountManager.shared.unmount(target: rec.mountPoint)
                } catch {
                    if !PrivilegeManager.isRoot {
                        do {
                            _ = try Self.runPrivilegedCLI(arguments: ["unmount", rec.mountPoint])
                        } catch {
                            errors.append("\(rec.mountPoint): \(error.localizedDescription)")
                        }
                    } else {
                        errors.append("\(rec.mountPoint): \(error.localizedDescription)")
                    }
                }
            }
            let failureMsg = errors.isEmpty ? nil : errors.joined(separator: "\n")
            await MainActor.run {
                self.endBusy(key)
                if let failureMsg {
                    self.lastError = failureMsg
                    self.statusMessage = "Some unmounts failed"
                    self.log("Unmount all warnings: \(failureMsg)")
                } else {
                    self.statusMessage = "Unmounted all volumes"
                    self.log("Unmounted all active Montserrat volumes")
                }
                self.refresh()
            }
        }
    }

    public func openMountPoint(_ path: String) {
        NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true))
    }

    public func copyToClipboard(_ text: String, label: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        statusMessage = "Copied \(label)"
    }

    public func openInTerminal(_ path: String) {
        let escaped = PrivilegeManager.escapeShellArgument(path)
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "tell application \"Terminal\"\nactivate\ndo script \"cd \(escaped)\"\nend tell"
        Task.detached {
            _ = try? CommandRunner.run("/usr/bin/osascript", arguments: ["-e", script], timeout: 5.0)
        }
    }

    public func openInTestDiskNG(target: String, preferPhotoRec: Bool = false) {
        lastError = nil
        statusMessage = preferPhotoRec ? "Preparing PhotoRec-NG..." : "Preparing TestDisk-NG..."
        Task.detached {
            do {
                let handoff = try RecoveryHandoff.prepareHandoff(target: target, preferPhotoRec: preferPhotoRec)
                let escapedCmd = handoff.shellCommand
                    .replacingOccurrences(of: "\\", with: "\\\\")
                    .replacingOccurrences(of: "\"", with: "\\\"")
                let scriptSource = "tell application \"Terminal\"\nactivate\ndo script \"\(escapedCmd)\"\nend tell"
                var appleScriptError: String?
                if let script = NSAppleScript(source: scriptSource) {
                    var err: NSDictionary?
                    script.executeAndReturnError(&err)
                    if let err = err {
                        appleScriptError = err[NSAppleScript.errorMessage] as? String ?? err.description
                    }
                }
                let scriptError = appleScriptError
                await MainActor.run {
                    self.log("Prepared recovery diagnostics at \(handoff.reportFileURL.path)")
                    if let scriptError {
                        self.log("Terminal launch warning: \(scriptError)")
                        self.lastError = "Could not open Terminal automatically: \(scriptError)"
                        self.statusMessage = "Recovery launch warning"
                    } else {
                        self.statusMessage = preferPhotoRec ? "Launched PhotoRec-NG" : "Launched TestDisk-NG"
                    }
                }
            } catch {
                await MainActor.run {
                    self.log("Recovery handoff failed: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "Recovery handoff failed"
                }
            }
        }
    }

    public func removeLegacyDaemon() {
        lastError = nil
        statusMessage = "Removing legacy daemon..."
        Task.detached {
            do {
                try PrivilegeManager.removeLegacyDaemon()
                await MainActor.run {
                    self.log("Removed legacy v1.x montserratd daemon")
                    self.statusMessage = "Legacy daemon removed"
                    self.refresh()
                }
            } catch {
                await MainActor.run {
                    self.log("Legacy daemon removal error: \(error.localizedDescription)")
                    self.lastError = error.localizedDescription
                    self.statusMessage = "Removal failed"
                }
            }
        }
    }

    public func log(_ message: String) {
        let timestamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logs.append(LogEntry("[\(timestamp)] \(message)"))
        if logs.count > 100 {
            logs.removeFirst()
        }
    }
}
