import SwiftUI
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
    @State private var showingLogs = false
    @State private var showingFormatSheet = false
    @State private var formatTarget = ""
    @State private var formatLabel = "Data"
    @State private var formatKind: FileSystemKind = .ext4
    @State private var showingLUKSSheet = false
    @State private var luksTarget = ""
    @State private var luksPassphrase = ""
    @State private var luksReadOnly = false
    @State private var showingRepairConfirmation = false
    @State private var repairTarget = ""
    @State private var showingPoolSheet = false
    @State private var poolSheetKind: FileSystemKind? = nil
    @State private var selectedPoolDevices: Set<String> = []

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

                Button(action: { model.refresh() }) {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Refresh disk list")
                .accessibilityLabel("Refresh disk list")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider()

            // Quick Controls Bar
            HStack(spacing: 10) {
                Toggle("Fakeroot", isOn: $model.useFakeroot)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 10))
                    .help("Map ext2/3/4 file permissions to current user on mount")

                if !model.daemonLoaded {
                    Toggle("Auto-Mount", isOn: $model.autoMountEnabled)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 10))
                        .help("Automatically mount supported drives while menu bar app is running")
                } else if model.daemonOutdated {
                    Text("Daemon: Outdated")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.orange)
                } else {
                    Text("Daemon: Active")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.montserratAccent)
                }

                Spacer()

                Menu("Mount...") {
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
                .help("Mount a backup bundle, disk image, or multi-disk OpenZFS/Btrfs pool")

                if model.daemonLoaded && model.daemonOutdated {
                    Button("Update Daemon") {
                        model.updateDaemon()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.mini)
                    .font(.system(size: 10))
                } else {
                    Button(model.daemonLoaded ? "Uninstall Daemon" : "Install Daemon") {
                        model.toggleDaemonInstall()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .font(.system(size: 10))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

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

                Button("Logs") {
                    showingLogs.toggle()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)

                Text("•")
                    .font(.system(size: 9))
                    .foregroundColor(.secondary.opacity(0.4))

                Button("Quit") {
                    NSApplication.shared.terminate(nil)
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .frame(width: 400)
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
            LogView(logs: model.logs)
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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "externaldrive")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)

                Text(disk.name)
                    .font(.system(size: 12, weight: .semibold))

                Text(disk.bsdName)
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)

                Spacer()

                Button("Eject") {
                    model.eject(disk: disk.bsdName)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .font(.system(size: 10, weight: .medium))
            }

            ForEach(disk.volumes) { vol in
                VolumeRow(
                    vol: vol,
                    model: model,
                    onFormat: { onFormat(vol.bsdName) },
                    onUnlockLUKS: { onUnlockLUKS(vol.bsdName) },
                    onRequestRepair: { onRequestRepair(vol.bsdName) },
                    onMountPool: { onMountPool(vol.bsdName, vol.fileSystem.kind) }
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

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(vol.isMounted ? Color.montserratAccent : Color.secondary.opacity(0.35))
                .frame(width: 6, height: 6)
                .accessibilityLabel(vol.isMounted ? "Mounted" : "Not mounted")

            Text(vol.fileSystem.label ?? vol.bsdName)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(.primary)
                .lineLimit(1)

            Text(vol.fileSystem.kind.displayName.uppercased())
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Color(NSColor.quaternaryLabelColor))
                .cornerRadius(3)

            Spacer()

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
                    model.unmount(target: vol.effectiveMountPoint ?? "/dev/\(vol.bsdName)")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .font(.system(size: 10, weight: .medium))
            } else if vol.fileSystem.kind.isSupportedByMontserrat {
                Button("Mount") {
                    model.mount(target: "/dev/\(vol.bsdName)", readOnly: false)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .font(.system(size: 10, weight: .semibold))

                Menu {
                    Button("Mount Read-Only") {
                        model.mount(target: "/dev/\(vol.bsdName)", readOnly: true)
                    }
                    if vol.fileSystem.kind == .btrfs {
                        Button("Mount Btrfs Pool...") {
                            onMountPool()
                        }
                    }
                    Button("Check (Read-Only)") {
                        model.checkReadOnly(target: "/dev/\(vol.bsdName)")
                    }
                    Button("Check and Repair...") {
                        onRequestRepair()
                    }
                    if model.testDiskNGPath != nil {
                        Divider()
                        Button("Recover Partition (TestDisk-NG)") {
                            model.openInTestDiskNG(target: "/dev/\(vol.bsdName)", preferPhotoRec: false)
                        }
                    }
                    if model.photoRecNGPath != nil {
                        Button("Carve Files (PhotoRec-NG)") {
                            model.openInTestDiskNG(target: "/dev/\(vol.bsdName)", preferPhotoRec: true)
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
                .accessibilityLabel("More Actions")
            } else if vol.fileSystem.kind == .hfsplus {
                Button("Mount Read-Only") {
                    model.mount(target: "/dev/\(vol.bsdName)", readOnly: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .font(.system(size: 10, weight: .semibold))

                Menu {
                    if model.canMountHFSPlusReadWrite(target: "/dev/\(vol.bsdName)") {
                        Button("Mount Read-Write") {
                            model.mount(target: "/dev/\(vol.bsdName)", readOnly: false, enableHFSPlusReadWrite: true)
                        }
                        Divider()
                    }
                    if model.testDiskNGPath != nil {
                        Button("Recover Partition (TestDisk-NG)") {
                            model.openInTestDiskNG(target: "/dev/\(vol.bsdName)", preferPhotoRec: false)
                        }
                    }
                    if model.photoRecNGPath != nil {
                        Button("Carve Files (PhotoRec-NG)") {
                            model.openInTestDiskNG(target: "/dev/\(vol.bsdName)", preferPhotoRec: true)
                        }
                    }
                    if model.testDiskNGPath != nil || model.photoRecNGPath != nil {
                        Divider()
                    }
                    Button("Format...") {
                        onFormat()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 14)
                .accessibilityLabel("More Actions")
            } else if vol.fileSystem.kind.isReadOnlySupported {
                Button("Mount Read-Only") {
                    model.mount(target: "/dev/\(vol.bsdName)", readOnly: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .font(.system(size: 10, weight: .semibold))

                Menu {
                    if vol.fileSystem.kind == .zfs {
                        Button("Mount ZFS Pool...") {
                            onMountPool()
                        }
                        Divider()
                    }
                    if model.testDiskNGPath != nil {
                        Button("Recover Partition (TestDisk-NG)") {
                            model.openInTestDiskNG(target: "/dev/\(vol.bsdName)", preferPhotoRec: false)
                        }
                    }
                    if model.photoRecNGPath != nil {
                        Button("Carve Files (PhotoRec-NG)") {
                            model.openInTestDiskNG(target: "/dev/\(vol.bsdName)", preferPhotoRec: true)
                        }
                    }
                    if model.testDiskNGPath != nil || model.photoRecNGPath != nil {
                        Divider()
                    }
                    Button("Format...") {
                        onFormat()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 14)
                .accessibilityLabel("More Actions")
            } else if vol.fileSystem.kind == .luks1 || vol.fileSystem.kind == .luks2 {
                Button("Unlock...") {
                    onUnlockLUKS()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .font(.system(size: 10, weight: .semibold))

                Menu {
                    if model.testDiskNGPath != nil {
                        Button("Recover Partition (TestDisk-NG)") {
                            model.openInTestDiskNG(target: "/dev/\(vol.bsdName)", preferPhotoRec: false)
                        }
                        Divider()
                    }
                    Button("Format...") {
                        onFormat()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 14)
                .accessibilityLabel("More Actions")
            } else if vol.fileSystem.kind == .lvm2 {
                Button("Activate VG") {
                    model.activateLVM2(target: "/dev/\(vol.bsdName)")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .font(.system(size: 10, weight: .semibold))

                Menu {
                    if model.testDiskNGPath != nil {
                        Button("Recover Partition (TestDisk-NG)") {
                            model.openInTestDiskNG(target: "/dev/\(vol.bsdName)", preferPhotoRec: false)
                        }
                        Divider()
                    }
                    Button("Format...") {
                        onFormat()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 14)
                .accessibilityLabel("More Actions")
            } else if vol.fileSystem.kind == .linuxRaid {
                Button("Assemble RAID") {
                    model.assembleRAID(target: "/dev/\(vol.bsdName)")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .font(.system(size: 10, weight: .semibold))

                Menu {
                    if model.testDiskNGPath != nil {
                        Button("Recover Partition (TestDisk-NG)") {
                            model.openInTestDiskNG(target: "/dev/\(vol.bsdName)", preferPhotoRec: false)
                        }
                        Divider()
                    }
                    Button("Format...") {
                        onFormat()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 14)
                .accessibilityLabel("More Actions")
            } else {
                Text(vol.fileSystem.kind.isContainer ? "Container" : "Detected")
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)

                Menu {
                    if model.testDiskNGPath != nil {
                        Button("Recover Partition (TestDisk-NG)") {
                            model.openInTestDiskNG(target: "/dev/\(vol.bsdName)", preferPhotoRec: false)
                        }
                    }
                    if model.photoRecNGPath != nil {
                        Button("Carve Files (PhotoRec-NG)") {
                            model.openInTestDiskNG(target: "/dev/\(vol.bsdName)", preferPhotoRec: true)
                        }
                    }
                    if model.testDiskNGPath != nil || model.photoRecNGPath != nil {
                        Divider()
                    }
                    Button("Format...") {
                        onFormat()
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .medium))
                }
                .menuStyle(.borderlessButton)
                .frame(width: 14)
                .accessibilityLabel("More Actions")
            }
        }
        .padding(.leading, 8)
        .padding(.vertical, 2)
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
                    Text("XFS (Linux Server)").tag(FileSystemKind.xfs)
                    Text("Btrfs (Linux Copy-on-Write)").tag(FileSystemKind.btrfs)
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
    let logs: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Activity and Engine Log")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("\(logs.count) entries")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.secondary)
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(logs.indices, id: \.self) { idx in
                        Text(logs[idx])
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.primary)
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
