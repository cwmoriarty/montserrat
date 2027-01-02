import SwiftUI
import UniformTypeIdentifiers
import MontserratCore

private extension Color {
    static let montserratAccent = Color(nsColor: NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return isDark
            ? NSColor(srgbRed: 0x74 / 255.0, green: 0xC6 / 255.0, blue: 0x9D / 255.0, alpha: 1.0)
            : NSColor(srgbRed: 0x2D / 255.0, green: 0x6A / 255.0, blue: 0x4F / 255.0, alpha: 1.0)
    })
}

struct DiskMenuView: View {
    @ObservedObject var model: AppModel
    let onOpenSetup: () -> Void
    @State private var showingLogs = false
    @State private var showingFormatSheet = false
    @State private var formatTarget = ""
    @State private var formatLabel = "Data"
    @State private var formatKind: FileSystemKind = .ext4
    @State private var showingLUKSSheet = false
    @State private var luksTarget = ""
    @State private var luksPassphrase = ""
    @State private var luksReadOnly = true
    @State private var showingRepairConfirmation = false
    @State private var repairTarget = ""
    @State private var showingPoolSheet = false
    @State private var poolSheetKind: FileSystemKind? = nil
    @State private var selectedPoolDevices: Set<String> = []
    @State private var inspectedVolume: VolumeInfo? = nil
    @State private var inspectedDiskName = ""
    @State private var isDropTargeted = false

    private var activeTotalCount: Int {
        model.activeMounts.count + model.containerSessions.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header bar
            HStack(spacing: 8) {
                Image(systemName: "internaldrive")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.primary)

                Text("Montserrat")
                    .font(.system(size: 13, weight: .semibold))

                Text("v\(model.appVersion)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color(NSColor.quaternaryLabelColor))
                    .cornerRadius(4)

                if let update = model.availableUpdate {
                    Button("Update v\(update.version)") {
                        model.openUpdateReleasePage()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.montserratAccent)
                    .controlSize(.mini)
                    .font(.system(size: 10, weight: .semibold))
                    .help("Download Montserrat v\(update.version) from GitHub Releases")
                }

                Spacer()

                if activeTotalCount >= 2 {
                    Button("Unmount All") {
                        model.unmountAll()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .font(.system(size: 10, weight: .medium))
                    .disabled(model.isBusy("__unmount_all__"))
                }

                Button(action: { model.refresh() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .keyboardShortcut("r", modifiers: .command)
                .help("Refresh disk list (⌘R)")
                .accessibilityLabel("Refresh disk list")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()

            // Quick Controls Bar
            HStack(spacing: 10) {
                Toggle("Launch at Login", isOn: Binding(
                    get: { model.launchAtLoginEnabled },
                    set: { model.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 10))
                .help("Start Montserrat automatically when you log in")

                Toggle("Auto-Mount", isOn: $model.autoMountEnabled)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10))
                    .help("Automatically mount supported drives while Montserrat is running")

                Toggle("Fakeroot", isOn: $model.useFakeroot)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10))
                    .help("Map ext2/3/4 file permissions to current user on mount")

                Spacer()

                Menu("Mount...") {
                    Button("Mount Disk Image...") {
                        model.chooseAndMountDiskImage()
                    }
                    Button("Mount Backup...") {
                        model.chooseAndMountBackupBundle()
                    }
                    Button("Mount Multi-Disk Pool...") {
                        poolSheetKind = nil
                        selectedPoolDevices = defaultPoolSelection(preferredKind: nil)
                        showingPoolSheet = true
                    }
                }
                .menuStyle(.borderedButton)
                .controlSize(.mini)
                .font(.system(size: 10))
                .fixedSize()
                .help("Mount a disk image, backup bundle, or multi-disk pool")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if model.launchAtLoginStatus == .requiresApproval {
                Divider()
                HStack(spacing: 8) {
                    Text("Login item needs approval")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.orange)

                    Spacer()

                    Button("Open Settings") {
                        model.openLoginItemsSettings()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .font(.system(size: 10))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }

            if let fskit = model.fskitStatus,
               (fskit.state == .registeredNeedsApproval || fskit.state == .disabled) {
                Divider()
                HStack(spacing: 8) {
                    Text("FSKit extension off")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)

                    Spacer()

                    Button("Enable") {
                        model.openFSKitSettings()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.montserratAccent)
                    .controlSize(.mini)
                    .font(.system(size: 10))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            } else if !model.fuseTInstalled, model.fskitStatus?.state != .enabled {
                Divider()
                HStack(spacing: 8) {
                    Text("FUSE-T not installed")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.orange)

                    Spacer()

                    Button("Copy Brew") {
                        model.copyFuseTInstallCommand()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .font(.system(size: 10))

                    Button("Download") {
                        model.openFuseTDownload()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.montserratAccent)
                    .controlSize(.mini)
                    .font(.system(size: 10))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }

            if model.hasLegacyDaemon {
                Divider()
                HStack(spacing: 8) {
                    Text("Legacy v1.x daemon detected")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.orange)

                    Spacer()

                    Button("Remove Legacy Daemon") {
                        model.removeLegacyDaemon()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .font(.system(size: 10))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }

            Divider()

            // Dismissible multi-line error banner
            if let errorMessage = model.lastError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.red)
                        .padding(.top, 1)
                        .accessibilityLabel("Error")

                    Text(errorMessage)
                        .font(.system(size: 11))
                        .foregroundColor(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Button(action: { model.clearError() }) {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Dismiss error")
                    .accessibilityLabel("Dismiss error")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.10))
                .overlay(
                    Rectangle()
                        .frame(height: 0.5)
                        .foregroundColor(Color.red.opacity(0.25)),
                    alignment: .bottom
                )
            }

            // Disk, Volume, and Active Session Content
            if model.disks.isEmpty && model.containerSessions.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "externaldrive")
                        .font(.system(size: 24, weight: .light))
                        .foregroundColor(.secondary.opacity(0.7))
                        .padding(.top, 18)

                    Text("No External Drives")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundColor(.secondary)
                        .padding(.bottom, 18)
                }
                .frame(maxWidth: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if !model.containerSessions.isEmpty {
                            ActiveSessionsSection(sessions: model.containerSessions, model: model)
                        }

                        ForEach(model.disks) { disk in
                            DiskCard(
                                disk: disk,
                                model: model,
                                onFormat: { bsd in
                                    formatTarget = "/dev/\(bsd)"
                                    showingFormatSheet = true
                                },
                                onUnlockLUKS: { bsd in
                                    luksTarget = "/dev/\(bsd)"
                                    luksPassphrase = ""
                                    showingLUKSSheet = true
                                },
                                onRequestRepair: { bsd in
                                    repairTarget = "/dev/\(bsd)"
                                    showingRepairConfirmation = true
                                },
                                onMountPool: { bsd, kind in
                                    poolSheetKind = kind
                                    var initial = defaultPoolSelection(preferredKind: kind)
                                    initial.insert("/dev/\(bsd)")
                                    selectedPoolDevices = initial
                                    showingPoolSheet = true
                                },
                                onInspect: { vol in
                                    inspectedDiskName = disk.name
                                    inspectedVolume = vol
                                }
                            )
                        }
                    }
                    .padding(12)
                }
                .frame(maxHeight: 320)
            }

            Divider()

            // Status and Footer Bar
            HStack(spacing: 8) {
                Circle()
                    .fill(model.activeMounts.isEmpty && model.containerSessions.isEmpty ? Color.secondary.opacity(0.4) : Color.montserratAccent)
                    .frame(width: 6, height: 6)
                    .accessibilityLabel(
                        model.activeMounts.isEmpty && model.containerSessions.isEmpty
                            ? "No active mounts or sessions"
                            : "\(model.activeMounts.count) active mount(s), \(model.containerSessions.count) active session(s)"
                    )

                Text(model.statusMessage)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .lineLimit(1)

                Spacer()

                Button("Setup") {
                    onOpenSetup()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
                .keyboardShortcut(",", modifiers: .command)

                Text("•")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary.opacity(0.4))

                Button("Logs") {
                    showingLogs.toggle()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
                .keyboardShortcut("l", modifiers: .command)

                Text("•")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary.opacity(0.4))

                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
                .keyboardShortcut("q", modifiers: .command)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(width: 416)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.montserratAccent, lineWidth: isDropTargeted ? 2 : 0)
                .padding(2)
        )
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            for provider in providers {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    let resolvedURL: URL?
                    if let data = item as? Data {
                        resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let url = item as? URL {
                        resolvedURL = url
                    } else if let str = item as? String {
                        resolvedURL = URL(string: str)
                    } else {
                        resolvedURL = nil
                    }
                    if let url = resolvedURL, url.isFileURL {
                        Task { @MainActor in
                            model.handleIncomingFileURLs([url])
                        }
                    }
                }
            }
            return true
        }
        .onChange(of: model.pendingLUKSFileTarget) { newTarget in
            if let path = newTarget {
                luksTarget = path
                luksPassphrase = ""
                showingLUKSSheet = true
                model.pendingLUKSFileTarget = nil
            }
        }
        .sheet(item: $inspectedVolume) { vol in
            VolumeDetailSheet(
                vol: vol,
                diskName: inspectedDiskName,
                stats: vol.effectiveMountPoint.flatMap { model.volumeStatsByMountPoint[$0] },
                onCopy: { text, label in model.copyToClipboard(text, label: label) },
                onOpenFinder: { path in model.openMountPoint(path) },
                onOpenTerminal: { path in model.openInTerminal(path) },
                onClose: { inspectedVolume = nil }
            )
        }
        .alert("Check and Repair Volume?", isPresented: $showingRepairConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Check and Repair", role: .destructive) {
                model.repair(target: repairTarget)
            }
        } message: {
            Text("Repairing \(repairTarget) modifies on-disk filesystem structures to fix errors. Make sure you have a backup before continuing.")
        }
        .sheet(isPresented: $showingFormatSheet) {
            FormatSheet(
                target: formatTarget,
                label: $formatLabel,
                type: $formatKind,
                onCancel: { showingFormatSheet = false },
                onFormat: {
                    model.format(target: formatTarget, type: formatKind, label: formatLabel)
                    showingFormatSheet = false
                }
            )
        }
        .sheet(isPresented: $showingLUKSSheet) {
            UnlockLUKSSheet(
                target: luksTarget,
                passphrase: $luksPassphrase,
                readOnly: $luksReadOnly,
                onCancel: {
                    luksPassphrase = ""
                    showingLUKSSheet = false
                },
                onUnlock: {
                    let pass = luksPassphrase
                    luksPassphrase = ""
                    showingLUKSSheet = false
                    model.unlockLUKS(target: luksTarget, passphrase: pass, readOnly: luksReadOnly)
                }
            )
        }
        .sheet(isPresented: $showingPoolSheet) {
            MountPoolSheet(
                disks: model.disks,
                preferredKind: poolSheetKind,
                selectedDevices: $selectedPoolDevices,
                onCancel: { showingPoolSheet = false },
                onMount: { orderedTargets in
                    showingPoolSheet = false
                    model.mountMultiDiskPool(targets: orderedTargets, poolKind: poolSheetKind)
                }
            )
        }
        .popover(isPresented: $showingLogs) {
            LogView(
                logs: model.logs,
                onCopyDiagnostics: { model.copyDiagnosticsToClipboard() },
                onClear: { model.clearLogs() }
            )
            .frame(width: 480, height: 280)
        }
    }

    private func defaultPoolSelection(preferredKind: FileSystemKind?) -> Set<String> {
        var selection = Set<String>()
        for disk in model.disks {
            for vol in disk.volumes where !vol.isMounted {
                let kind = vol.fileSystem.kind
                if let preferredKind {
                    if kind == preferredKind {
                        selection.insert("/dev/\(vol.bsdName)")
                    }
                } else if kind == .zfs || kind == .btrfs {
                    selection.insert("/dev/\(vol.bsdName)")
                }
            }
        }
        return selection
    }
}

struct ActiveSessionsSection: View {
    let sessions: [UnlockedContainerSession]
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "lock.open.fill")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)

                Text("Active Sessions")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.secondary)

                Spacer()

                Text("\(sessions.count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            ForEach(sessions) { session in
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color.montserratAccent)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel("Active session")

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(session.volumeName)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.primary)
                                .lineLimit(1)

                            Text(session.containerKind.uppercased())
                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                .foregroundColor(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color(NSColor.quaternaryLabelColor))
                                .cornerRadius(3)
                        }

                        if let mnt = session.mountedVolumePoint {
                            Text(mnt)
                                .font(.system(size: 9, design: .monospaced))
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer()

                    let openPath = session.mountedVolumePoint ?? session.mapperMountPoint
                    if !openPath.isEmpty {
                        Button("Open") {
                            model.openMountPoint(openPath)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .font(.system(size: 10, weight: .medium))
                    }

                    Button(session.containerKind.lowercased().contains("luks") ? "Lock" : "Close") {
                        model.closeContainer(session)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .font(.system(size: 10, weight: .medium))
                    .disabled(model.isBusy(session.id))
                }
                .padding(.leading, 4)
                .padding(.vertical, 2)
            }
        }
        .padding(10)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(NSColor.separatorColor).opacity(0.5), lineWidth: 0.5)
        )
    }
}

struct DiskCard: View {
    let disk: DiskInfo
    @ObservedObject var model: AppModel
    let onFormat: (String) -> Void
    let onUnlockLUKS: (String) -> Void
    let onRequestRepair: (String) -> Void
    let onMountPool: (String, FileSystemKind) -> Void
    let onInspect: (VolumeInfo) -> Void

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private var connectionBadge: String? {
        guard let raw = disk.connection?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower.contains("thunderbolt") { return "TB" }
        if lower.contains("disk image") { return "IMG" }
        if lower.contains("usb") { return "USB" }
        if lower.contains("nvme") { return "NVMe" }
        if lower.contains("sata") { return "SATA" }
        return raw.uppercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: disk.isDiskImage ? "doc.zipper" : "externaldrive")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)

                Text(disk.name)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)

                Text(disk.bsdName)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)

                if disk.size > 0 {
                    Text(Self.byteFormatter.string(fromByteCount: Int64(min(disk.size, UInt64(Int64.max)))))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                if let bus = connectionBadge {
                    Text(bus)
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color(NSColor.quaternaryLabelColor))
                        .cornerRadius(3)
                }

                Spacer()

                Button("Eject") {
                    model.eject(disk: disk.bsdName)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .font(.system(size: 10, weight: .medium))
                .disabled(model.isBusy(disk.bsdName))
            }

            ForEach(disk.volumes) { vol in
                VolumeRow(
                    vol: vol,
                    model: model,
                    onFormat: { onFormat(vol.bsdName) },
                    onUnlockLUKS: { onUnlockLUKS(vol.bsdName) },
                    onRequestRepair: { onRequestRepair(vol.bsdName) },
                    onMountPool: { onMountPool(vol.bsdName, vol.fileSystem.kind) },
                    onInspect: { onInspect(vol) }
                )
            }
        }
        .padding(10)
        .background(Color(NSColor.controlBackgroundColor))
        .cornerRadius(6)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(Color(NSColor.separatorColor).opacity(0.5), lineWidth: 0.5)
        )
    }
}

struct VolumeRow: View {
    let vol: VolumeInfo
    @ObservedObject var model: AppModel
    let onFormat: () -> Void
    let onUnlockLUKS: () -> Void
    let onRequestRepair: () -> Void
    let onMountPool: () -> Void
    let onInspect: () -> Void

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private var devPath: String { "/dev/\(vol.bsdName)" }

    private var isUnverifiedLinuxGPT: Bool {
        !vol.fileSystem.isVerified &&
        vol.partitionType?.uppercased() == "0FC63DAF-8483-4772-8E79-3D69D8477DE4"
    }

    private var badgeText: String {
        if isUnverifiedLinuxGPT {
            return "LINUX"
        }
        return vol.fileSystem.kind.displayName.uppercased()
    }

    private var needsCheckBadge: Bool {
        switch vol.fileSystem.state {
        case .needsRecovery, .needsCheck, .backupSuperblockRecoverable:
            return true
        default:
            return false
        }
    }

    private var rowIsBusy: Bool {
        model.isBusy(devPath) ||
        model.isBusy(vol.bsdName) ||
        (vol.effectiveMountPoint.map { model.isBusy($0) } ?? false)
    }

    private var mountedStats: MountedVolumeStats? {
        vol.effectiveMountPoint.flatMap { model.volumeStatsByMountPoint[$0] }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Circle()
                    .fill(vol.isMounted ? Color.montserratAccent : Color.secondary.opacity(0.35))
                    .frame(width: 6, height: 6)
                    .accessibilityLabel(vol.isMounted ? "Mounted" : "Not mounted")

                Text(vol.fileSystem.label ?? vol.bsdName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                Text(badgeText)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Color(NSColor.quaternaryLabelColor))
                    .cornerRadius(3)

                if vol.isMounted, let stats = mountedStats {
                    if let engine = stats.engineBadge {
                        Text(engine)
                            .font(.system(size: 8, weight: .semibold, design: .monospaced))
                            .foregroundColor(.montserratAccent)
                            .padding(.horizontal, 3)
                            .padding(.vertical, 1)
                            .background(Color.montserratAccent.opacity(0.14))
                            .cornerRadius(3)
                    }
                    Text(stats.readOnly ? "RO" : "RW")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(Color(NSColor.quaternaryLabelColor))
                        .cornerRadius(3)
                } else if vol.size > 0 {
                    Text(Self.byteFormatter.string(fromByteCount: Int64(min(vol.size, UInt64(Int64.max)))))
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }

                if needsCheckBadge {
                    Text("CHECK")
                        .font(.system(size: 8, weight: .bold, design: .monospaced))
                        .foregroundColor(.orange)
                        .padding(.horizontal, 3)
                        .padding(.vertical, 1)
                        .background(Color.orange.opacity(0.14))
                        .cornerRadius(3)
                        .help(vol.fileSystem.state.description)
                }

                Spacer()

                if rowIsBusy {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.75)
                }

                if vol.isMounted {
                    if let mnt = vol.effectiveMountPoint {
                        Button("Open") {
                            model.openMountPoint(mnt)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .font(.system(size: 10, weight: .medium))
                    }

                    Button("Unmount") {
                        model.unmount(target: vol.effectiveMountPoint ?? devPath)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .font(.system(size: 10, weight: .medium))
                    .disabled(rowIsBusy)

                    Menu {
                        if let mnt = vol.effectiveMountPoint {
                            Button("Open in Terminal") {
                                model.openInTerminal(mnt)
                            }
                            Button("Copy Mount Path") {
                                model.copyToClipboard(mnt, label: "mount path")
                            }
                            Divider()
                        }
                        Button("Inspect...") {
                            onInspect()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 14)
                    .accessibilityLabel("More Actions")
                } else if vol.fileSystem.kind.isSupportedByMontserrat {
                    Button("Mount") {
                        model.mount(target: devPath, readOnly: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.montserratAccent)
                    .controlSize(.mini)
                    .font(.system(size: 10, weight: .semibold))
                    .disabled(rowIsBusy)

                    Menu {
                        Button("Mount Read-Only") {
                            model.mount(target: devPath, readOnly: true)
                        }
                        if isUnverifiedLinuxGPT {
                            Button("Unlock LUKS...") {
                                onUnlockLUKS()
                            }
                        }
                        Button("Inspect...") {
                            onInspect()
                        }
                        Divider()
                        Button("Check (Read-Only)") {
                            model.checkReadOnly(target: devPath)
                        }
                        Button("Check and Repair...") {
                            onRequestRepair()
                        }
                        if model.testDiskNGPath != nil {
                            Divider()
                            Button("Recover Partition (TestDisk-NG)") {
                                model.openInTestDiskNG(target: devPath, preferPhotoRec: false)
                            }
                        }
                        if model.photoRecNGPath != nil {
                            Button("Carve Files (PhotoRec-NG)") {
                                model.openInTestDiskNG(target: devPath, preferPhotoRec: true)
                            }
                        }
                        Divider()
                        Button("Format...") {
                            onFormat()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 14)
                    .disabled(rowIsBusy)
                    .accessibilityLabel("More Actions")
                } else if vol.fileSystem.kind.isReadOnlySupported {
                    Button("Mount Read-Only") {
                        model.mount(target: devPath, readOnly: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .font(.system(size: 10, weight: .semibold))
                    .disabled(rowIsBusy)

                    Menu {
                        if vol.fileSystem.kind == .zfs {
                            Button("Mount ZFS Pool...") {
                                onMountPool()
                            }
                            Divider()
                        } else if vol.fileSystem.kind == .btrfs {
                            Button("Mount Btrfs Pool...") {
                                onMountPool()
                            }
                            Divider()
                        }
                        Button("Inspect...") {
                            onInspect()
                        }
                        if model.testDiskNGPath != nil {
                            Divider()
                            Button("Recover Partition (TestDisk-NG)") {
                                model.openInTestDiskNG(target: devPath, preferPhotoRec: false)
                            }
                        }
                        if model.photoRecNGPath != nil {
                            Button("Carve Files (PhotoRec-NG)") {
                                model.openInTestDiskNG(target: devPath, preferPhotoRec: true)
                            }
                        }
                        Divider()
                        Button("Format...") {
                            onFormat()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 14)
                    .disabled(rowIsBusy)
                    .accessibilityLabel("More Actions")
                } else if vol.fileSystem.kind == .luks1 || vol.fileSystem.kind == .luks2 {
                    Button("Unlock...") {
                        onUnlockLUKS()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.montserratAccent)
                    .controlSize(.mini)
                    .font(.system(size: 10, weight: .semibold))
                    .disabled(rowIsBusy)

                    Menu {
                        Button("Inspect...") {
                            onInspect()
                        }
                        if model.testDiskNGPath != nil {
                            Divider()
                            Button("Recover Partition (TestDisk-NG)") {
                                model.openInTestDiskNG(target: devPath, preferPhotoRec: false)
                            }
                        }
                        Divider()
                        Button("Format...") {
                            onFormat()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 14)
                    .disabled(rowIsBusy)
                    .accessibilityLabel("More Actions")
                } else if vol.fileSystem.kind == .lvm2 {
                    Button("Activate VG") {
                        model.activateLVM2(target: devPath)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.montserratAccent)
                    .controlSize(.mini)
                    .font(.system(size: 10, weight: .semibold))
                    .disabled(rowIsBusy)

                    Menu {
                        Button("Inspect...") {
                            onInspect()
                        }
                        if model.testDiskNGPath != nil {
                            Divider()
                            Button("Recover Partition (TestDisk-NG)") {
                                model.openInTestDiskNG(target: devPath, preferPhotoRec: false)
                            }
                        }
                        Divider()
                        Button("Format...") {
                            onFormat()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 14)
                    .disabled(rowIsBusy)
                    .accessibilityLabel("More Actions")
                } else if vol.fileSystem.kind == .linuxRaid {
                    Button("Assemble RAID") {
                        model.assembleRAID(target: devPath)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.montserratAccent)
                    .controlSize(.mini)
                    .font(.system(size: 10, weight: .semibold))
                    .disabled(rowIsBusy)

                    Menu {
                        Button("Inspect...") {
                            onInspect()
                        }
                        if model.testDiskNGPath != nil {
                            Divider()
                            Button("Recover Partition (TestDisk-NG)") {
                                model.openInTestDiskNG(target: devPath, preferPhotoRec: false)
                            }
                        }
                        Divider()
                        Button("Format...") {
                            onFormat()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 14)
                    .disabled(rowIsBusy)
                    .accessibilityLabel("More Actions")
                } else {
                    Text(vol.fileSystem.kind.isContainer ? "Container" : "Detected")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)

                    Menu {
                        Button("Inspect...") {
                            onInspect()
                        }
                        if model.testDiskNGPath != nil {
                            Divider()
                            Button("Recover Partition (TestDisk-NG)") {
                                model.openInTestDiskNG(target: devPath, preferPhotoRec: false)
                            }
                        }
                        if model.photoRecNGPath != nil {
                            Button("Carve Files (PhotoRec-NG)") {
                                model.openInTestDiskNG(target: devPath, preferPhotoRec: true)
                            }
                        }
                        Divider()
                        Button("Format...") {
                            onFormat()
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .menuStyle(.borderlessButton)
                    .frame(width: 14)
                    .disabled(rowIsBusy)
                    .accessibilityLabel("More Actions")
                }
            }

            if vol.isMounted, let stats = mountedStats, stats.totalBytes > 0 {
                HStack(spacing: 8) {
                    ProgressView(value: stats.usedFraction)
                        .tint(.montserratAccent)
                        .controlSize(.mini)
                        .frame(maxWidth: 110)

                    let freeText = Self.byteFormatter.string(fromByteCount: Int64(min(stats.availableBytes, UInt64(Int64.max))))
                    let totalText = Self.byteFormatter.string(fromByteCount: Int64(min(stats.totalBytes, UInt64(Int64.max))))
                    Text("\(freeText) free of \(totalText)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                .padding(.leading, 12)
            }
        }
        .padding(.leading, 8)
        .padding(.vertical, 2)
    }
}

struct VolumeDetailSheet: View {
    let vol: VolumeInfo
    let diskName: String
    let stats: MountedVolumeStats?
    let onCopy: (String, String) -> Void
    let onOpenFinder: (String) -> Void
    let onOpenTerminal: (String) -> Void
    let onClose: () -> Void

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "internaldrive")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(.montserratAccent)
                Text(vol.fileSystem.label ?? vol.bsdName)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(vol.fileSystem.kind.displayName.uppercased())
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color(NSColor.quaternaryLabelColor))
                    .cornerRadius(4)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                detailRow(label: "Device", value: "/dev/\(vol.bsdName)", copyLabel: "device path")
                detailRow(label: "Disk", value: "\(diskName) (\(vol.wholeDiskBSDName))")
                detailRow(label: "Filesystem", value: vol.fileSystem.kind.displayName + (vol.fileSystem.isVerified ? "" : " (unverified)"))
                detailRow(label: "State", value: vol.fileSystem.state.description)
                if vol.size > 0 {
                    detailRow(label: "Size", value: Self.byteFormatter.string(fromByteCount: Int64(min(vol.size, UInt64(Int64.max)))))
                }
                if let stats, stats.totalBytes > 0 {
                    let freeStr = Self.byteFormatter.string(fromByteCount: Int64(min(stats.availableBytes, UInt64(Int64.max))))
                    let totalStr = Self.byteFormatter.string(fromByteCount: Int64(min(stats.totalBytes, UInt64(Int64.max))))
                    detailRow(label: "Capacity", value: "\(freeStr) free of \(totalStr)")
                    let modeStr = stats.readOnly ? "Read-Only" : "Read-Write"
                    if let engine = stats.engineBadge {
                        detailRow(label: "Mount", value: "\(engine) • \(modeStr)")
                    } else {
                        detailRow(label: "Mount", value: modeStr)
                    }
                }
                if let mnt = vol.effectiveMountPoint {
                    detailRow(label: "Path", value: mnt, copyLabel: "mount path")
                }
                if let uuid = vol.fileSystem.uuid ?? vol.partitionUUID, !uuid.isEmpty {
                    detailRow(label: "UUID", value: uuid, copyLabel: "UUID")
                }
                if let pType = vol.partitionType, !pType.isEmpty {
                    detailRow(label: "Partition", value: pType)
                }
            }

            Divider()

            HStack(spacing: 8) {
                if let mnt = vol.effectiveMountPoint {
                    Button("Finder") {
                        onOpenFinder(mnt)
                    }
                    .controlSize(.small)

                    Button("Terminal") {
                        onOpenTerminal(mnt)
                    }
                    .controlSize(.small)
                }
                Spacer()
                Button("Done", action: onClose)
                    .buttonStyle(.borderedProminent)
                    .tint(.montserratAccent)
                    .keyboardShortcut(.defaultAction)
                    .controlSize(.small)
            }
        }
        .padding(16)
        .frame(width: 360)
    }

    @ViewBuilder
    private func detailRow(label: String, value: String, copyLabel: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.system(size: 10, weight: .medium))
                .foregroundColor(.secondary)
                .frame(width: 72, alignment: .trailing)

            Text(value)
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.primary)
                .textSelection(.enabled)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let copyLabel {
                Button(action: { onCopy(value, copyLabel) }) {
                    Image(systemName: "doc.on.doc")
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Copy \(copyLabel)")
                .accessibilityLabel("Copy \(copyLabel)")
            }
        }
    }
}

struct FormatSheet: View {
    let target: String
    @Binding var label: String
    @Binding var type: FileSystemKind
    let onCancel: () -> Void
    let onFormat: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Format Partition: \(target)")
                .font(.system(size: 13, weight: .semibold))

            VStack(alignment: .leading, spacing: 6) {
                Text("Volume Name")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)

                TextField("Label", text: $label)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Filesystem Type")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)

                Picker("Filesystem Type", selection: $type) {
                    Text("ext4 (Linux Standard)").tag(FileSystemKind.ext4)
                    Text("ext3 (Linux Journaled)").tag(FileSystemKind.ext3)
                    Text("ext2 (Linux Legacy)").tag(FileSystemKind.ext2)
                    Text("NTFS (Windows Standard)").tag(FileSystemKind.ntfs)
                }
                .labelsHidden()
                .pickerStyle(.radioGroup)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Caution: All files and structures on \(target) will be erased permanently.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(NSColor.controlBackgroundColor))
            .cornerRadius(6)

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)

                Button("Format", action: onFormat)
                    .buttonStyle(.borderedProminent)
            }
            .padding(.top, 4)
        }
        .padding(16)
        .frame(width: 340)
    }
}

struct UnlockLUKSSheet: View {
    let target: String
    @Binding var passphrase: String
    @Binding var readOnly: Bool
    let onCancel: () -> Void
    let onUnlock: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Unlock Encrypted Volume: \(target)")
                .font(.system(size: 13, weight: .semibold))

            VStack(alignment: .leading, spacing: 6) {
                Text("LUKS Passphrase")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(.secondary)

                SecureField("Enter passphrase", text: $passphrase)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
            }

            Toggle("Mount Read-Only", isOn: $readOnly)
                .toggleStyle(.checkbox)
                .font(.system(size: 11))

            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)

                Button("Unlock and Mount", action: onUnlock)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(passphrase.isEmpty)
            }
            .padding(.top, 4)
        }
        .padding(16)
        .frame(width: 340)
    }
}

struct MountPoolSheet: View {
    let disks: [DiskInfo]
    let preferredKind: FileSystemKind?
    @Binding var selectedDevices: Set<String>
    let onCancel: () -> Void
    let onMount: ([String]) -> Void

    private struct CandidatePartition: Identifiable {
        let id: String
        let devPath: String
        let bsdName: String
        let diskName: String
        let label: String?
        let fsName: String
        let isPoolMember: Bool
        let matchesPreferred: Bool
        let sizeText: String
    }

    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private var titleText: String {
        switch preferredKind {
        case .btrfs: return "Mount Multi-Disk Btrfs Pool"
        case .zfs: return "Mount Multi-Disk OpenZFS Pool"
        default: return "Mount Multi-Disk Pool"
        }
    }

    private var subtitleText: String {
        switch preferredKind {
        case .btrfs:
            return "Select two or more partitions from the same Btrfs pool (RAID0/1/1C3/1C4/10/5/6). Mounted read-only."
        case .zfs:
            return "Select two or more partitions from the same OpenZFS pool (stripe, mirror, or RAID-Z1/Z2). Mounted read-only."
        default:
            return "Select two or more partitions from the same OpenZFS or Btrfs pool. Mounted read-only."
        }
    }

    private var candidates: [CandidatePartition] {
        var items: [CandidatePartition] = []
        for disk in disks {
            for vol in disk.volumes where !vol.isMounted {
                let devPath = "/dev/\(vol.bsdName)"
                let kind = vol.fileSystem.kind
                let isPool = (kind == .zfs || kind == .btrfs)
                let matchesPref = preferredKind.map { kind == $0 } ?? isPool
                items.append(
                    CandidatePartition(
                        id: devPath,
                        devPath: devPath,
                        bsdName: vol.bsdName,
                        diskName: disk.name,
                        label: vol.fileSystem.label,
                        fsName: kind.displayName.uppercased(),
                        isPoolMember: isPool,
                        matchesPreferred: matchesPref,
                        sizeText: Self.byteFormatter.string(fromByteCount: Int64(min(vol.size, UInt64(Int64.max))))
                    )
                )
            }
        }
        return items.sorted { lhs, rhs in
            if lhs.matchesPreferred != rhs.matchesPreferred {
                return lhs.matchesPreferred
            }
            if lhs.isPoolMember != rhs.isPoolMember {
                return lhs.isPoolMember
            }
            return lhs.bsdName.localizedStandardCompare(rhs.bsdName) == .orderedAscending
        }
    }

    private var orderedSelectedTargets: [String] {
        candidates.map(\.devPath).filter { selectedDevices.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(titleText)
                    .font(.system(size: 13, weight: .semibold))

                Text(subtitleText)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if candidates.isEmpty {
                Text("No external partitions detected. Connect your pool drives and refresh.")
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(6)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(candidates) { item in
                            Toggle(isOn: Binding(
                                get: { selectedDevices.contains(item.devPath) },
                                set: { isOn in
                                    if isOn {
                                        selectedDevices.insert(item.devPath)
                                    } else {
                                        selectedDevices.remove(item.devPath)
                                    }
                                }
                            )) {
                                HStack(spacing: 8) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(item.bsdName)
                                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                                .foregroundColor(.primary)

                                            if let label = item.label, !label.isEmpty {
                                                Text(label)
                                                    .font(.system(size: 11, weight: .medium))
                                                    .foregroundColor(.primary)
                                                    .lineLimit(1)
                                            }

                                            Text(item.fsName)
                                                .font(.system(size: 9, weight: .bold, design: .monospaced))
                                                .foregroundColor(item.matchesPreferred ? .accentColor : .secondary)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(Color(NSColor.quaternaryLabelColor))
                                                .cornerRadius(3)
                                        }

                                        Text("\(item.diskName) • \(item.sizeText)")
                                            .font(.system(size: 10))
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }

                                    Spacer()
                                }
                            }
                            .toggleStyle(.checkbox)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .background(Color(NSColor.controlBackgroundColor))
                            .cornerRadius(6)
                        }
                    }
                }
                .frame(maxHeight: 220)
            }

            HStack(spacing: 8) {
                Text("\(orderedSelectedTargets.count) selected (2+ required)")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)

                Spacer()

                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)

                Button("Mount Pool") {
                    onMount(orderedSelectedTargets)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(orderedSelectedTargets.count < 2)
            }
            .padding(.top, 4)
        }
        .padding(16)
        .frame(width: 400)
    }
}

struct LogView: View {
    let logs: [LogEntry]
    let onCopyDiagnostics: () -> Void
    let onClear: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Logs")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("\(logs.count)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)
                Button("Copy Diagnostics", action: onCopyDiagnostics)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .font(.system(size: 10))
                if !logs.isEmpty {
                    Button("Clear", action: onClear)
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .font(.system(size: 10))
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(logs) { entry in
                        Text(entry.text)
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.primary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(8)
            }
            .background(Color(NSColor.textBackgroundColor))
            .cornerRadius(6)
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Color(NSColor.separatorColor).opacity(0.5), lineWidth: 0.5)
            )
        }
        .padding(14)
    }
}

struct WelcomeSetupView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "externaldrive.badge.checkmark")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundColor(.montserratAccent)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Montserrat v\(model.appVersion)")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Runs from your menu bar.")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                if let fskit = model.fskitStatus, fskit.osSupported {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(fskit.state == .enabled ? Color.montserratAccent : Color.orange)
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Apple FSKit")
                                .font(.system(size: 11, weight: .semibold))
                            Text(fskit.state == .enabled ? "Enabled" : "Turn on in File System Extensions")
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        if fskit.state != .enabled {
                            Button("Open Settings") {
                                model.openFSKitSettings()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.montserratAccent)
                            .controlSize(.small)
                        }
                    }
                }

                HStack(spacing: 8) {
                    Circle()
                        .fill(model.fuseTInstalled ? Color.montserratAccent : Color.orange)
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("FUSE-T")
                            .font(.system(size: 11, weight: .semibold))
                        Text(model.fuseTInstalled ? "Installed" : "Needed for NTFS, LUKS, LVM, RAID")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    if !model.fuseTInstalled {
                        Button("Copy Brew") {
                            model.copyFuseTInstallCommand()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("Download") {
                            model.openFuseTDownload()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.montserratAccent)
                        .controlSize(.small)
                    }
                }

                Toggle("Launch at Login", isOn: Binding(
                    get: { model.launchAtLoginEnabled },
                    set: { model.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))

                Toggle("Open in Finder on mount", isOn: Binding(
                    get: { model.revealInFinderOnMount },
                    set: { model.setRevealInFinderOnMount($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
            }

            Divider()

            HStack(spacing: 8) {
                Button("Refresh") {
                    model.refresh()
                }
                .controlSize(.small)

                Button("Copy Diagnostics") {
                    model.copyDiagnosticsToClipboard()
                }
                .controlSize(.small)

                Spacer()

                Button("Done") {
                    UserDefaults.standard.set(true, forKey: "montserrat.hasCompletedFirstLaunch")
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(.montserratAccent)
                .keyboardShortcut(.defaultAction)
                .controlSize(.small)
            }
        }
        .padding(18)
        .frame(width: 360)
        .onAppear {
            model.refresh()
        }
    }
}
