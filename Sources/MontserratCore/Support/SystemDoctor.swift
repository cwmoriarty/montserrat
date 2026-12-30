import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum DoctorCheckStatus: String, Codable, Sendable {
    case ok
    case warning
    case error
}

public struct DoctorCheck: Codable, Sendable, Identifiable {
    public let id: String
    public let title: String
    public let status: DoctorCheckStatus
    public let detail: String
    public let remediation: String?

    public init(
        id: String,
        title: String,
        status: DoctorCheckStatus,
        detail: String,
        remediation: String? = nil
    ) {
        self.id = id
        self.title = title
        self.status = status
        self.detail = detail
        self.remediation = remediation
    }
}

public struct DoctorReport: Codable, Sendable {
    public let appVersion: String
    public let macOSVersion: String
    public let architecture: String
    public let isRoot: Bool
    public let fskit: EngineRegistry.FSKitExtensionStatus
    public let fuseTInstalled: Bool
    public let cliOnPath: String?
    public let legacyDaemonPresent: Bool
    public let activeMountsCount: Int
    public let activeContainersCount: Int
    public let checks: [DoctorCheck]

    public var hasErrors: Bool {
        checks.contains { $0.status == .error }
    }

    public var hasWarnings: Bool {
        checks.contains { $0.status == .warning }
    }

    public func formattedPlainText() -> String {
        var lines: [String] = [
            "Montserrat Diagnostics",
            "  Version:      \(appVersion)",
            "  macOS:        \(macOSVersion)",
            "  Architecture: \(architecture)",
            "  Privileges:   \(isRoot ? "root" : "standard user")",
            "  Mounts:       \(activeMountsCount) active, \(activeContainersCount) container session(s)",
            ""
        ]
        for check in checks {
            let tag: String
            switch check.status {
            case .ok: tag = "[OK]  "
            case .warning: tag = "[WARN]"
            case .error: tag = "[ERR] "
            }
            lines.append("\(tag) \(check.title): \(check.detail)")
            if let fix = check.remediation, !fix.isEmpty {
                lines.append("       Fix: \(fix)")
            }
        }
        return lines.joined(separator: "\n")
    }
}

public enum SystemDoctor {
    public static func currentArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    public static func findCLIOnStandardPath() -> String? {
        let fm = FileManager.default
        let standardPaths = [
            "/usr/local/bin/montserrat",
            "/opt/homebrew/bin/montserrat"
        ]
        return standardPaths.first { fm.isExecutableFile(atPath: $0) }
    }

    public static func run() -> DoctorReport {
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let arch = currentArchitecture()
        let isRoot = PrivilegeManager.isRoot
        let fskit = EngineRegistry.inspectFSKitExtensionStatus()
        let fuseTInstalled = EngineRegistry.isFuseTInstalled()
        let engines = EngineRegistry.discover()
        let cliOnPath = findCLIOnStandardPath()
        let legacyDaemon = PrivilegeManager.hasLegacyDaemonInstalled()
        let activeMounts = MountManager.shared.activeMounts()
        let activeContainers = ContainerManager.shared.activeSessions()

        var checks: [DoctorCheck] = []

        // 1. Native Apple FSKit check
        switch fskit.state {
        case .enabled:
            checks.append(DoctorCheck(
                id: "fskit",
                title: "Apple FSKit Extension",
                status: .ok,
                detail: fskit.registeredPath ?? fskit.bundlePath ?? "Enabled"
            ))
        case .registeredNeedsApproval:
            checks.append(DoctorCheck(
                id: "fskit",
                title: "Apple FSKit Extension",
                status: .warning,
                detail: "Registered, awaiting approval in System Settings",
                remediation: "Open System Settings -> General -> Login Items & Extensions -> File System Extensions and enable Montserrat File System."
            ))
        case .disabled:
            checks.append(DoctorCheck(
                id: "fskit",
                title: "Apple FSKit Extension",
                status: .warning,
                detail: "Disabled in System Settings",
                remediation: "Enable Montserrat File System under System Settings -> General -> Login Items & Extensions -> File System Extensions."
            ))
        case .notRegistered:
            checks.append(DoctorCheck(
                id: "fskit",
                title: "Apple FSKit Extension",
                status: .warning,
                detail: "Bundled at \(fskit.bundlePath ?? "unknown"), not registered yet",
                remediation: "Move Montserrat.app to /Applications and launch it once so macOS discovers Contents/Extensions/MontserratFSKit.appex."
            ))
        case .missingBundle:
            checks.append(DoctorCheck(
                id: "fskit",
                title: "Apple FSKit Extension",
                status: .warning,
                detail: "MontserratFSKit.appex not found in bundle",
                remediation: "Install Montserrat.app from the signed DMG or Homebrew cask."
            ))
        case .unsupportedOS:
            checks.append(DoctorCheck(
                id: "fskit",
                title: "Apple FSKit Extension",
                status: .ok,
                detail: "Not required on macOS 13-15.3 (uses FUSE-T)"
            ))
        }

        // 2. FUSE-T Runtime check
        if fuseTInstalled {
            checks.append(DoctorCheck(
                id: "fuse-t",
                title: "FUSE-T Runtime",
                status: .ok,
                detail: "Installed (required for NTFS, LUKS, LVM2, RAID, backups, and macOS 13-15.3)"
            ))
        } else {
            let status: DoctorCheckStatus = (fskit.state == .enabled) ? .warning : .error
            checks.append(DoctorCheck(
                id: "fuse-t",
                title: "FUSE-T Runtime",
                status: status,
                detail: "Not installed",
                remediation: "Install FUSE-T: brew install --cask macos-fuse-t/homebrew-cask/fuse-t (or download from https://www.fuse-t.org/)."
            ))
        }

        // 3. Bundled Filesystem Engines
        let requiredEngines: [(String, String?)] = [
            ("fuse2fs", engines.fuse2fs),
            ("ntfs-3g", engines.ntfs3g),
            ("mke2fs", engines.mke2fs),
            ("e2fsck", engines.e2fsck),
            ("mkntfs", engines.mkntfs),
            ("ntfsfix", engines.ntfsfix),
            ("legacyfs-mount", engines.legacyfsMount),
            ("apple-explorer-mount", engines.appleExplorerMount),
            ("montserrat-mapper", engines.montserratMapper)
        ]
        let missingEngines = requiredEngines.filter { $0.1 == nil }.map(\.0)
        if missingEngines.isEmpty {
            checks.append(DoctorCheck(
                id: "engines",
                title: "Bundled Engines",
                status: .ok,
                detail: "All \(requiredEngines.count) filesystem engines available"
            ))
        } else {
            checks.append(DoctorCheck(
                id: "engines",
                title: "Bundled Engines",
                status: .error,
                detail: "Missing: \(missingEngines.joined(separator: ", "))",
                remediation: "Reinstall Montserrat.app or run ./scripts/build.sh."
            ))
        }

        // 4. CLI on PATH
        if let cliOnPath {
            checks.append(DoctorCheck(
                id: "cli",
                title: "CLI on PATH",
                status: .ok,
                detail: cliOnPath
            ))
        } else {
            checks.append(DoctorCheck(
                id: "cli",
                title: "CLI on PATH",
                status: .warning,
                detail: "montserrat not linked in /usr/local/bin or /opt/homebrew/bin",
                remediation: "Run: sudo ln -sf /Applications/Montserrat.app/Contents/Resources/bin/montserrat /usr/local/bin/montserrat"
            ))
        }

        // 5. Legacy v1.x Daemon check
        if legacyDaemon {
            checks.append(DoctorCheck(
                id: "legacy-daemon",
                title: "Legacy v1.x Daemon",
                status: .warning,
                detail: "Old com.cwmoriarty.montserratd LaunchDaemon is still installed",
                remediation: "Run: sudo montserrat cleanup-daemon"
            ))
        } else {
            checks.append(DoctorCheck(
                id: "legacy-daemon",
                title: "Legacy v1.x Daemon",
                status: .ok,
                detail: "Clean (no legacy root daemon)"
            ))
        }

        return DoctorReport(
            appVersion: MontserratVersion.runtimeVersion,
            macOSVersion: osVer,
            architecture: arch,
            isRoot: isRoot,
            fskit: fskit,
            fuseTInstalled: fuseTInstalled,
            cliOnPath: cliOnPath,
            legacyDaemonPresent: legacyDaemon,
            activeMountsCount: activeMounts.count,
            activeContainersCount: activeContainers.count,
            checks: checks
        )
    }
}
