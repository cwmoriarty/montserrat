import Foundation
#if canImport(Darwin)
import Darwin
#endif

public enum PrivilegeManager {
    public static var isRoot: Bool {
        return geteuid() == 0
    }

    public static let legacyDaemonPlistLabel = "com.cwmoriarty.montserratd"
    public static let legacyDaemonPlistPath = "/Library/LaunchDaemons/\(legacyDaemonPlistLabel).plist"
    public static let legacyNewsyslogConfPath = "/etc/newsyslog.d/montserrat.conf"
    public static let legacySupportDir = "/Library/Application Support/Montserrat"

    /// Escapes a single argument safely for POSIX shell execution.
    public static func escapeShellArgument(_ arg: String) -> String {
        "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Executes a shell command with root privileges, prompting GUI admin dialog if needed.
    public static func runPrivileged(command: String) throws -> CommandResult {
        if isRoot {
            return try CommandRunner.runShell(command)
        }

        let escapedCmd = command.replacingOccurrences(of: "\\", with: "\\\\")
                                .replacingOccurrences(of: "\"", with: "\\\"")
        let script = "do shell script \"\(escapedCmd)\" with administrator privileges"
        return try CommandRunner.run("/usr/bin/osascript", arguments: ["-e", script])
    }

    /// Returns true if a legacy v1.x `com.cwmoriarty.montserratd` LaunchDaemon or staged support directory exists.
    public static func hasLegacyDaemonInstalled() -> Bool {
        let fm = FileManager.default
        if fm.fileExists(atPath: legacyDaemonPlistPath) || fm.fileExists(atPath: legacySupportDir) {
            return true
        }
        if let res = try? CommandRunner.run("/bin/launchctl", arguments: ["print", "system/\(legacyDaemonPlistLabel)"], timeout: 5.0),
           res.isSuccess {
            return true
        }
        return false
    }

    /// Cleanly unloads and removes the legacy v1.x root LaunchDaemon and its staged files.
    public static func removeLegacyDaemon() throws {
        let escapedPlist = escapeShellArgument(legacyDaemonPlistPath)
        let escapedNewsyslog = escapeShellArgument(legacyNewsyslogConfPath)
        let escapedSupportDir = escapeShellArgument(legacySupportDir)
        let cmd = "/bin/launchctl unload -w \(escapedPlist) 2>/dev/null; rm -f \(escapedPlist) \(escapedNewsyslog); rm -rf \(escapedSupportDir)"
        let result = try runPrivileged(command: cmd)
        guard result.isSuccess else {
            throw MontserratError.commandFailed("removeLegacyDaemon", exitCode: result.exitCode, output: result.stderr)
        }
    }
}
