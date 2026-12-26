import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct NFSExportEntry: Sendable {
    public let path: String
    public let options: String
    public let clients: String

    public init(path: String, options: String, clients: String) {
        self.path = path
        self.options = options
        self.clients = clients
    }
}

public enum NFSShareTool {
    public static let exportsFilePath = "/etc/exports"

    /// Filters /etc/exports content in pure Swift, removing any line exporting the target mountPoint.
    /// Avoids shell grep exit-code 1 failure when removing the last remaining export line.
    public static func filterExports(content: String, removingMountPoint mountPoint: String) -> String {
        let cleanPath = URL(fileURLWithPath: mountPoint).standardized.path
        let quotedTarget = "\"\(cleanPath)\""
        let lines = content.components(separatedBy: .newlines)
        let kept = lines.filter { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { return false }
            if trimmed == quotedTarget ||
               trimmed.hasPrefix(quotedTarget + " ") ||
               trimmed.hasPrefix(quotedTarget + "\t") {
                return false
            }
            if trimmed == cleanPath ||
               trimmed.hasPrefix(cleanPath + " ") ||
               trimmed.hasPrefix(cleanPath + "\t") {
                return false
            }
            return true
        }
        return kept.isEmpty ? "" : (kept.joined(separator: "\n") + "\n")
    }

    /// Strictly validates an NFS client/network specification for `/etc/exports`.
    /// Rejects whitespace, control characters, leading `-` (which would inject export flags),
    /// and any character outside `[A-Za-z0-9.:/-]`.
    public static func isValidAllowedNetwork(_ network: String) -> Bool {
        guard !network.isEmpty, !network.hasPrefix("-") else { return false }
        guard network.range(of: "^[A-Za-z0-9.:/-]+$", options: .regularExpression) != nil else {
            return false
        }
        return network.unicodeScalars.allSatisfy {
            !CharacterSet.whitespacesAndNewlines.contains($0) &&
            !CharacterSet.controlCharacters.contains($0)
        }
    }

    /// Re-exports a mounted Montserrat volume via macOS nfsd.
    /// Defaults to localhost (127.0.0.1) without -alldirs unless explicitly specified.
    public static func exportShare(
        mountPoint: String,
        allowedNetwork: String = "127.0.0.1",
        allDirs: Bool = false,
        readOnly: Bool = true
    ) throws {
        let cleanPath = URL(fileURLWithPath: mountPoint).standardized.path
        let hasInvalidPathChars = cleanPath.contains("\"") || cleanPath.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\r"
        }
        guard !hasInvalidPathChars else {
            throw MontserratError.mountFailed(cleanPath, details: "Invalid characters in NFS export mount path.")
        }
        guard isValidAllowedNetwork(allowedNetwork) else {
            throw MontserratError.mountFailed(cleanPath, details: "Invalid characters or option injection in NFS allowedNetwork: '\(allowedNetwork)'.")
        }
        guard MountTable.isMountPoint(cleanPath) else {
            throw MontserratError.mountFailed(cleanPath, details: "Target is not currently mounted.")
        }

        var flags: [String] = ["-maproot=nobody"]
        if readOnly {
            flags.append("-ro")
        }
        if allDirs {
            flags.append("-alldirs")
        }
        let flagStr = flags.joined(separator: " ")
        let exportLine = "\"\(cleanPath)\" \(flagStr) \(allowedNetwork)"

        let existing = (try? String(contentsOfFile: exportsFilePath, encoding: .utf8)) ?? ""
        var updated = filterExports(content: existing, removingMountPoint: cleanPath)
        updated += exportLine + "\n"

        try writeExportsAndReload(content: updated, enableNfsd: true)
    }

    /// Unexports a mounted volume from /etc/exports in pure Swift.
    public static func unexportShare(mountPoint: String) throws {
        let cleanPath = URL(fileURLWithPath: mountPoint).standardized.path
        let existing = (try? String(contentsOfFile: exportsFilePath, encoding: .utf8)) ?? ""
        let updated = filterExports(content: existing, removingMountPoint: cleanPath)

        try writeExportsAndReload(content: updated, enableNfsd: false)
    }

    private static func writeExportsAndReload(content: String, enableNfsd: Bool) throws {
        if PrivilegeManager.isRoot {
            try content.write(toFile: exportsFilePath, atomically: true, encoding: .utf8)
            if enableNfsd {
                _ = try? CommandRunner.run("/sbin/nfsd", arguments: ["enable"])
            }
            let res = try CommandRunner.run("/sbin/nfsd", arguments: ["update"])
            guard res.isSuccess else {
                throw MontserratError.commandFailed("nfsd update", exitCode: res.exitCode, output: res.stderr)
            }
        } else {
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("montserrat_exports_\(UUID().uuidString).tmp")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            #if canImport(Darwin)
            let payload = Data(content.utf8)
            let fd = Darwin.open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
            guard fd >= 0 else {
                throw MontserratError.commandFailed("nfsd export update", exitCode: 1, output: "Unable to create temporary exports file.")
            }
            let wroteOK: Bool = payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return payload.isEmpty }
                var total = 0
                while total < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: total), raw.count - total)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    total += n
                }
                return true
            }
            Darwin.close(fd)
            guard wroteOK else {
                throw MontserratError.commandFailed("nfsd export update", exitCode: 1, output: "Unable to write temporary exports file.")
            }
            #else
            try content.write(to: tempURL, atomically: true, encoding: .utf8)
            #endif

            let nfsCmd = enableNfsd ? "/sbin/nfsd enable && /sbin/nfsd update" : "/sbin/nfsd update"
            let cmd = "/usr/bin/install -m 644 -o root -g wheel \(PrivilegeManager.escapeShellArgument(tempURL.path)) \(exportsFilePath) && \(nfsCmd)"
            let res = try PrivilegeManager.runPrivileged(command: cmd)
            guard res.isSuccess else {
                throw MontserratError.commandFailed("nfsd export update", exitCode: res.exitCode, output: res.stderr)
            }
        }
    }

    /// Lists currently configured NFS export lines
    public static func listExports() -> [String] {
        guard let content = try? String(contentsOfFile: exportsFilePath, encoding: .utf8) else {
            return []
        }
        return content
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }
}
