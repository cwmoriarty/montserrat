import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum PrivilegeManager {
    public static var isRoot: Bool {
        return geteuid() == 0
    }

    public static let daemonPlistLabel = "com.cwmoriarty.montserratd"
    public static let daemonPlistPath = "/Library/LaunchDaemons/\(daemonPlistLabel).plist"
    public static let newsyslogConfPath = "/etc/newsyslog.d/montserrat.conf"
    public static let newsyslogConfContent = "/var/log/montserratd*.log 644 5 10240 * J\n"
    public static let installedDaemonPath = "\(EngineRegistry.privilegedSupportDir)/bin/montserratd"
    public static let installedCLIPath = "\(EngineRegistry.privilegedSupportDir)/bin/montserrat"
    public static let installedMke2fsConfPath = "\(EngineRegistry.privilegedSupportDir)/conf/mke2fs.conf"
    public static let installedFSKitAppexPath = "\(EngineRegistry.privilegedSupportDir)/FSKit/MontserratFSKit.appex"

    /// Escapes a single argument safely for POSIX shell execution.
    public static func escapeShellArgument(_ arg: String) -> String {
        "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Executes a shell command with root privileges, prompting GUI dialog if necessary
    public static func runPrivileged(command: String) throws -> CommandResult {
        if isRoot {
            return try CommandRunner.runShell(command)
        }

        let escapedCmd = command.replacingOccurrences(of: "\\", with: "\\\\")
                                .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedCmd)\" with administrator privileges"
        return try CommandRunner.run("/usr/bin/osascript", arguments: ["-e", script])
    }

    /// Generates launchd plist XML content for auto-mount background daemon.
    /// Points strictly to the root-owned privileged daemon path.
    public static func generateLaunchdPlist(daemonExecutablePath: String = installedDaemonPath) -> String {
        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(daemonPlistLabel)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(daemonExecutablePath)</string>
                <string>--foreground</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>StandardOutPath</key>
            <string>/var/log/montserratd.log</string>
            <key>StandardErrorPath</key>
            <string>/var/log/montserratd.err.log</string>
        </dict>
        </plist>
        """
    }

    private static func findMke2fsConf(near daemonExecutablePath: String) -> String? {
        let daemonDir = URL(fileURLWithPath: daemonExecutablePath).deletingLastPathComponent().path
        var candidates: [String] = [
            "\(daemonDir)/../conf/mke2fs.conf",
            "\(daemonDir)/../Resources/conf/mke2fs.conf",
            installedMke2fsConfPath,
            "/opt/homebrew/opt/montserrat/conf/mke2fs.conf",
            "/opt/homebrew/share/montserrat/conf/mke2fs.conf",
            "/usr/local/share/montserrat/conf/mke2fs.conf"
        ]
        if let resDir = Bundle.main.resourceURL?.path {
            candidates.insert("\(resDir)/conf/mke2fs.conf", at: 0)
        }
        if !isRoot {
            let cwd = FileManager.default.currentDirectoryPath
            candidates.append("\(cwd)/dist/conf/mke2fs.conf")
            candidates.append("\(cwd)/engines/conf/mke2fs.conf")
        }
        let fm = FileManager.default
        return candidates.first { fm.fileExists(atPath: $0) }
    }

    /// Stages the daemon, CLI, config, FSKit extension, and all discovered engine binaries
    /// into a root-owned directory (/Library/Application Support/Montserrat) with root:wheel
    /// permissions, installs newsyslog rotation config, then installs and loads the LaunchDaemon plist.
    public static func installDaemon(daemonExecutablePath: String) throws {
        let supportDir = EngineRegistry.privilegedSupportDir
        let paths = EngineRegistry.discover()
        let fm = FileManager.default

        let resolvedDaemon = URL(fileURLWithPath: daemonExecutablePath).resolvingSymlinksInPath().path
        var copyCommands: [String] = [
            "/usr/bin/install -d -m 755 -o root -g wheel \(escapeShellArgument("\(supportDir)/bin"))",
            "/usr/bin/install -d -m 755 -o root -g wheel \(escapeShellArgument("\(supportDir)/run"))",
            "/usr/bin/install -d -m 755 -o root -g wheel \(escapeShellArgument("\(supportDir)/conf"))",
            "/usr/bin/install -d -m 755 -o root -g wheel \(escapeShellArgument("\(supportDir)/FSKit"))",
            "/usr/bin/install -d -m 755 -o root -g wheel \(escapeShellArgument("\(supportDir)/engines/bin"))",
            "/usr/bin/install -d -m 755 -o root -g wheel \(escapeShellArgument("\(supportDir)/engines/sbin"))"
        ]
        if resolvedDaemon != installedDaemonPath {
            copyCommands.append("/usr/bin/install -m 755 -o root -g wheel \(escapeShellArgument(resolvedDaemon)) \(escapeShellArgument(installedDaemonPath))")
        }

        // Stage the `montserrat` CLI binary (root-owned 0755) alongside the daemon.
        let siblingCLI = URL(fileURLWithPath: daemonExecutablePath)
            .deletingLastPathComponent()
            .appendingPathComponent("montserrat").path
        let cliSource: String?
        if fm.isExecutableFile(atPath: siblingCLI) {
            cliSource = URL(fileURLWithPath: siblingCLI).resolvingSymlinksInPath().path
        } else {
            cliSource = EngineRegistry.findBinary("montserrat", requireRootOwned: false)
        }
        if let cliSource, cliSource != installedCLIPath {
            copyCommands.append("/usr/bin/install -m 755 -o root -g wheel \(escapeShellArgument(cliSource)) \(escapeShellArgument(installedCLIPath))")
        }

        // Stage mke2fs.conf if available.
        if let mke2fsConf = findMke2fsConf(near: daemonExecutablePath),
           URL(fileURLWithPath: mke2fsConf).resolvingSymlinksInPath().path != installedMke2fsConfPath {
            copyCommands.append("/usr/bin/install -m 644 -o root -g wheel \(escapeShellArgument(mke2fsConf)) \(escapeShellArgument(installedMke2fsConfPath))")
        }

        // Stage MontserratFSKit.appex if available.
        if let fskitAppex = EngineRegistry.findFSKitExtensionBundle() {
            let resolvedAppex = URL(fileURLWithPath: fskitAppex).resolvingSymlinksInPath().path
            if resolvedAppex != installedFSKitAppexPath {
                let escSrc = escapeShellArgument(resolvedAppex)
                let escDst = escapeShellArgument(installedFSKitAppexPath)
                copyCommands.append("/bin/rm -rf \(escDst)")
                copyCommands.append("/bin/cp -R \(escSrc) \(escDst)")
                copyCommands.append("/usr/sbin/chown -R root:wheel \(escDst)")
                copyCommands.append("/bin/chmod -R go-w \(escDst)")
            }
        }

        let binEngines = [
            paths.fuse2fs,
            paths.ntfs3g,
            paths.ntfsfix,
            paths.xfsfuse,
            paths.btrfsfuse,
            paths.montserratMapper,
            paths.legacyfs,
            paths.legacyfsMount,
            paths.appleExplorer,
            paths.appleExplorerMount
        ].compactMap { $0 }
        for bin in binEngines {
            let resolved = URL(fileURLWithPath: bin).resolvingSymlinksInPath().path
            let name = URL(fileURLWithPath: resolved).lastPathComponent
            let dst = "\(supportDir)/engines/bin/\(name)"
            if resolved != dst {
                copyCommands.append("/usr/bin/install -m 755 -o root -g wheel \(escapeShellArgument(resolved)) \(escapeShellArgument(dst))")
            }
        }
        if paths.legacyfsMount != nil {
            for alias in EngineRegistry.legacyFSDriverAliases {
                copyCommands.append("/bin/ln -sf legacyfs-mount \(escapeShellArgument("\(supportDir)/engines/bin/\(alias)"))")
            }
        }

        let sbinEngines = [
            paths.mke2fs,
            paths.e2fsck,
            paths.mkntfs,
            paths.mkxfs,
            paths.xfsck,
            paths.mkbtrfs,
            paths.btrfsck
        ].compactMap { $0 }
        for sbin in sbinEngines {
            let resolved = URL(fileURLWithPath: sbin).resolvingSymlinksInPath().path
            let name = URL(fileURLWithPath: resolved).lastPathComponent
            let dst = "\(supportDir)/engines/sbin/\(name)"
            if resolved != dst {
                copyCommands.append("/usr/bin/install -m 755 -o root -g wheel \(escapeShellArgument(resolved)) \(escapeShellArgument(dst))")
            }
        }

        let plistContent = generateLaunchdPlist(daemonExecutablePath: installedDaemonPath)

        if isRoot {
            let setupScript = copyCommands.joined(separator: " && ")
            let stageRes = try CommandRunner.runShell(setupScript)
            guard stageRes.isSuccess else {
                throw MontserratError.commandFailed("installDaemon stage", exitCode: stageRes.exitCode, output: stageRes.stderr)
            }

            try plistContent.write(toFile: daemonPlistPath, atomically: true, encoding: .utf8)
            Darwin.chown(daemonPlistPath, 0, 0)
            Darwin.chmod(daemonPlistPath, 0o644)

            if fm.fileExists(atPath: "/etc/newsyslog.d") {
                try? newsyslogConfContent.write(toFile: newsyslogConfPath, atomically: true, encoding: .utf8)
                Darwin.chown(newsyslogConfPath, 0, 0)
                Darwin.chmod(newsyslogConfPath, 0o644)
            }

            _ = try? CommandRunner.run("/bin/launchctl", arguments: ["unload", daemonPlistPath])
            let loadRes = try CommandRunner.run("/bin/launchctl", arguments: ["load", "-w", daemonPlistPath])
            guard loadRes.isSuccess else {
                throw MontserratError.commandFailed("launchctl load", exitCode: loadRes.exitCode, output: loadRes.stderr)
            }
        } else {
            let tempURL = fm.temporaryDirectory
                .appendingPathComponent("\(daemonPlistLabel)_\(UUID().uuidString).plist")
            let tempNewsyslogURL = fm.temporaryDirectory
                .appendingPathComponent("montserrat_newsyslog_\(UUID().uuidString).conf")
            defer {
                try? fm.removeItem(at: tempURL)
                try? fm.removeItem(at: tempNewsyslogURL)
            }
            try plistContent.write(to: tempURL, atomically: true, encoding: .utf8)
            try newsyslogConfContent.write(to: tempNewsyslogURL, atomically: true, encoding: .utf8)

            let escapedTempPath = escapeShellArgument(tempURL.path)
            let escapedPlistPath = escapeShellArgument(daemonPlistPath)
            let escapedTempNewsyslog = escapeShellArgument(tempNewsyslogURL.path)
            let escapedNewsyslogPath = escapeShellArgument(newsyslogConfPath)
            copyCommands.append("/usr/bin/install -m 644 -o root -g wheel \(escapedTempPath) \(escapedPlistPath)")
            copyCommands.append("( [ ! -d /etc/newsyslog.d ] || /usr/bin/install -m 644 -o root -g wheel \(escapedTempNewsyslog) \(escapedNewsyslogPath) )")
            copyCommands.append("/bin/launchctl unload \(escapedPlistPath) 2>/dev/null || true")
            copyCommands.append("/bin/launchctl load -w \(escapedPlistPath)")

            let fullCmd = copyCommands.joined(separator: " && ")
            let result = try runPrivileged(command: fullCmd)
            guard result.isSuccess else {
                throw MontserratError.commandFailed("installDaemon", exitCode: result.exitCode, output: result.stderr)
            }
        }
    }

    /// Unloads and uninstalls the launchd daemon and removes staged privileged helper binaries
    public static func uninstallDaemon() throws {
        let supportDir = EngineRegistry.privilegedSupportDir
        let escapedPlist = escapeShellArgument(daemonPlistPath)
        let escapedNewsyslog = escapeShellArgument(newsyslogConfPath)
        let escapedSupportDir = escapeShellArgument(supportDir)
        let uninstallCmd = "/bin/launchctl unload -w \(escapedPlist) 2>/dev/null; rm -f \(escapedPlist) \(escapedNewsyslog); rm -rf \(escapedSupportDir)"
        let result = try runPrivileged(command: uninstallCmd)
        guard result.isSuccess else {
            throw MontserratError.commandFailed("uninstallDaemon", exitCode: result.exitCode, output: result.stderr)
        }
    }

    /// Checks if the LaunchDaemon is currently loaded in the system domain (works for both root and non-root callers)
    public static func isDaemonLoaded() -> Bool {
        if let printResult = try? CommandRunner.run("/bin/launchctl", arguments: ["print", "system/\(daemonPlistLabel)"]),
           printResult.isSuccess {
            return true
        }
        guard let result = try? CommandRunner.run("/bin/launchctl", arguments: ["list", daemonPlistLabel]) else {
            return false
        }
        return result.isSuccess
    }

    /// Returns true when the staged root-owned daemon binary differs from the current app/Homebrew daemon binary.
    public static func isDaemonOutdated() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: installedDaemonPath),
              let activeDaemon = EngineRegistry.findBinary("montserratd", requireRootOwned: false) else {
            return false
        }
        let resolvedActive = URL(fileURLWithPath: activeDaemon).resolvingSymlinksInPath().path
        let resolvedInstalled = URL(fileURLWithPath: installedDaemonPath).resolvingSymlinksInPath().path
        if resolvedActive == resolvedInstalled {
            return false
        }
        guard let activeAttrs = try? fm.attributesOfItem(atPath: resolvedActive),
              let installedAttrs = try? fm.attributesOfItem(atPath: resolvedInstalled),
              let activeSize = activeAttrs[.size] as? UInt64,
              let installedSize = installedAttrs[.size] as? UInt64 else {
            return false
        }
        if activeSize != installedSize {
            return true
        }
        return !fm.contentsEqual(atPath: resolvedActive, andPath: resolvedInstalled)
    }
}
