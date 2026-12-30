import Foundation
#if canImport(Darwin)
import Darwin
#endif

public struct EnginePaths: Sendable {
    public let fuse2fs: String?
    public let ntfs3g: String?
    public let ntfsfix: String?
    public let montserratMapper: String?
    public let legacyfs: String?
    public let legacyfsMount: String?
    public let appleExplorer: String?
    public let appleExplorerMount: String?
    public let mke2fs: String?
    public let e2fsck: String?
    public let mkntfs: String?

    public init(
        fuse2fs: String? = nil,
        ntfs3g: String? = nil,
        ntfsfix: String? = nil,
        montserratMapper: String? = nil,
        legacyfs: String? = nil,
        legacyfsMount: String? = nil,
        appleExplorer: String? = nil,
        appleExplorerMount: String? = nil,
        mke2fs: String? = nil,
        e2fsck: String? = nil,
        mkntfs: String? = nil
    ) {
        self.fuse2fs = fuse2fs
        self.ntfs3g = ntfs3g
        self.ntfsfix = ntfsfix
        self.montserratMapper = montserratMapper
        self.legacyfs = legacyfs
        self.legacyfsMount = legacyfsMount
        self.appleExplorer = appleExplorer
        self.appleExplorerMount = appleExplorerMount
        self.mke2fs = mke2fs
        self.e2fsck = e2fsck
        self.mkntfs = mkntfs
    }
}

public enum EngineRegistry {
    /// Read-only FUSE driver aliases backed by `legacyfs-mount`.
    public static let legacyFSDriverAliases: [String] = [
        "fuse-reiserfs",
        "fuse-minix",
        "fuse-cramfs",
        "fuse-romfs",
        "fuse-iso9660",
        "fuse-squashfs",
        "fuse-erofs",
        "fuse-ufs",
        "fuse-jfs",
        "fuse-sysv",
        "fuse-btrfs",
        "fuse-xfs",
        "fuse-udf",
        "fuse-f2fs",
        "fuse-zfs",
        "fuse-bcachefs"
    ]

    /// Discovers paths for all available filesystem engines
    public static func discover(customSearchPaths: [String] = []) -> EnginePaths {
        return EnginePaths(
            fuse2fs: findBinary("fuse2fs", in: customSearchPaths),
            ntfs3g: findBinary("ntfs-3g", in: customSearchPaths),
            ntfsfix: findBinary("ntfsfix", in: customSearchPaths),
            montserratMapper: findBinary("montserrat-mapper", in: customSearchPaths),
            legacyfs: findBinary("legacyfs", in: customSearchPaths),
            legacyfsMount: findBinary("legacyfs-mount", in: customSearchPaths),
            appleExplorer: findBinary("apple-explorer", in: customSearchPaths),
            appleExplorerMount: findBinary("apple-explorer-mount", in: customSearchPaths),
            mke2fs: findBinary("mke2fs", in: customSearchPaths),
            e2fsck: findBinary("e2fsck", in: customSearchPaths),
            mkntfs: findBinary("mkntfs", in: customSearchPaths)
        )
    }

    public static func findBinary(
        _ name: String,
        in customPaths: [String] = [],
        requireRootOwned: Bool? = nil,
        requireElevatedSafe: Bool? = nil
    ) -> String? {
        let isRunningAsRoot = (geteuid() == 0)
        let mustBeRootOwned = requireRootOwned ?? false
        let mustBeElevatedSafe = mustBeRootOwned || isRunningAsRoot || (requireElevatedSafe ?? false)

        var searchDirs: [String] = []
        if !mustBeElevatedSafe {
            searchDirs.append(contentsOf: customPaths)
        }

        // 1. Application Bundle resource paths (Montserrat.app/Contents/Resources)
        if let resURL = Bundle.main.resourceURL {
            let resDir = resURL.path
            searchDirs.append("\(resDir)/bin")
            searchDirs.append("\(resDir)/engines/bin")
            searchDirs.append("\(resDir)/engines/sbin")
        }

        // 2. Executable-relative paths (Homebrew formula prefix, app bundle, install.sh prefix)
        if let execURL = Bundle.main.executableURL {
            let rawExecDir = execURL.deletingLastPathComponent().path
            let resolvedExecDir = execURL.resolvingSymlinksInPath().deletingLastPathComponent().path
            let execDirs = (rawExecDir == resolvedExecDir) ? [rawExecDir] : [rawExecDir, resolvedExecDir]
            for execDir in execDirs {
                searchDirs.append(execDir)
                searchDirs.append("\(execDir)/engines/bin")
                searchDirs.append("\(execDir)/engines/sbin")
                searchDirs.append("\(execDir)/../engines/bin")
                searchDirs.append("\(execDir)/../engines/sbin")
                searchDirs.append("\(execDir)/../Resources/bin")
                searchDirs.append("\(execDir)/../Resources/engines/bin")
                searchDirs.append("\(execDir)/../Resources/engines/sbin")
                searchDirs.append("\(execDir)/../Helpers/engines/bin")
                searchDirs.append("\(execDir)/../Helpers/engines/sbin")
                searchDirs.append("\(execDir)/../bin")
                searchDirs.append("\(execDir)/../share/montserrat/engines/bin")
                searchDirs.append("\(execDir)/../share/montserrat/engines/sbin")
                searchDirs.append("\(execDir)/../engines/out/bin")
                searchDirs.append("\(execDir)/../engines/out/sbin")
            }
        }

        // 3. Standard system, app bundle, and Homebrew prefixes
        searchDirs.append("/Applications/Montserrat.app/Contents/Resources/bin")
        searchDirs.append("/Applications/Montserrat.app/Contents/Resources/engines/bin")
        searchDirs.append("/Applications/Montserrat.app/Contents/Resources/engines/sbin")
        searchDirs.append("/usr/local/share/montserrat/engines/bin")
        searchDirs.append("/usr/local/share/montserrat/engines/sbin")
        searchDirs.append("/opt/homebrew/opt/montserrat/bin")
        searchDirs.append("/opt/homebrew/opt/montserrat/engines/bin")
        searchDirs.append("/opt/homebrew/opt/montserrat/engines/sbin")
        searchDirs.append("/opt/homebrew/share/montserrat/engines/bin")
        searchDirs.append("/opt/homebrew/share/montserrat/engines/sbin")
        searchDirs.append("/opt/homebrew/opt/testdisk-ng/bin")
        searchDirs.append("/usr/local/opt/testdisk-ng/bin")
        searchDirs.append("/usr/local/bin")
        searchDirs.append("/usr/local/sbin")
        searchDirs.append("/opt/homebrew/bin")
        searchDirs.append("/opt/homebrew/sbin")
        searchDirs.append("/usr/bin")
        searchDirs.append("/bin")

        // 4. Working directory build output (only for non-root, non-elevated development builds)
        if !mustBeElevatedSafe {
            let currentDir = FileManager.default.currentDirectoryPath
            searchDirs.append("\(currentDir)/dist/bin")
            searchDirs.append("\(currentDir)/dist/engines/bin")
            searchDirs.append("\(currentDir)/dist/engines/sbin")
            searchDirs.append("\(currentDir)/engines/out/bin")
            searchDirs.append("\(currentDir)/engines/out/sbin")
        }

        let fm = FileManager.default
        for dir in searchDirs {
            let candidate = "\(dir)/\(name)"
            guard fm.isExecutableFile(atPath: candidate) else { continue }
            let resolved = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
            if isBinarySafeToExecute(
                atPath: resolved,
                requireRootOwned: mustBeRootOwned,
                requireElevatedSafe: mustBeElevatedSafe
            ) {
                return resolved
            }
        }
        return nil
    }

    internal struct ElevatedTrustPolicy {
        let trustedPrefixes: [String]
        let strictRootPrefixes: [String]
        let userOwnedPrefixes: [String]
        let ancestorStopPath: String

        static let production = ElevatedTrustPolicy(
            trustedPrefixes: [
                "/Library/Application Support/Montserrat/",
                "/Library/PrivilegedHelperTools/",
                "/Applications/Montserrat.app/",
                "/opt/homebrew/",
                "/usr/local/",
                "/usr/bin/",
                "/bin/",
                "/usr/sbin/",
                "/sbin/"
            ],
            strictRootPrefixes: [
                "/Library/Application Support/Montserrat/",
                "/Library/PrivilegedHelperTools/"
            ],
            userOwnedPrefixes: [
                "/Applications/Montserrat.app/",
                "/opt/homebrew/",
                "/usr/local/"
            ],
            ancestorStopPath: "/"
        )
    }

    private static func isAdminUser(_ uid: uid_t) -> Bool {
        if uid == 0 { return true }
        #if canImport(Darwin)
        guard let pw = getpwuid(uid) else { return false }
        let baseGid = Int32(pw.pointee.pw_gid)
        if baseGid == 80 { return true }
        var ngroups: Int32 = 32
        var groups = [Int32](repeating: 0, count: Int(ngroups))
        if getgrouplist(pw.pointee.pw_name, baseGid, &groups, &ngroups) < 0 {
            groups = [Int32](repeating: 0, count: Int(ngroups))
            _ = getgrouplist(pw.pointee.pw_name, baseGid, &groups, &ngroups)
        }
        return groups.prefix(Int(max(0, ngroups))).contains(80)
        #else
        return false
        #endif
    }

    private static func isTrustedLocalOwner(_ uid: uid_t) -> Bool {
        if uid == 0 { return true }
        let ruid = getuid()
        if ruid != 0 && uid == ruid { return true }
        let euid = geteuid()
        if euid != 0 && uid == euid { return true }
        if let sudoUIDStr = ProcessInfo.processInfo.environment["SUDO_UID"],
           let sudoUID = uid_t(sudoUIDStr),
           sudoUID != 0,
           uid == sudoUID {
            return true
        }
        #if canImport(Darwin)
        var consoleSt = stat()
        if stat("/dev/console", &consoleSt) == 0, consoleSt.st_uid != 0, uid == consoleSt.st_uid {
            return true
        }
        #endif
        return isAdminUser(uid)
    }

    private static func hasSafeElevatedPermissions(_ st: stat) -> Bool {
        if (st.st_mode & S_IWOTH) != 0 { return false }
        if (st.st_mode & S_IWGRP) != 0 && st.st_gid != 0 && st.st_gid != 80 { return false }
        return true
    }

    private static func hasStrictRootPermissions(_ st: stat) -> Bool {
        return st.st_uid == 0 && (st.st_mode & (S_IWGRP | S_IWOTH)) == 0
    }

    /// Validates that an executable file is a regular file, not world-writable,
    /// and (when required by root/daemon execution) resides in a non-world-writable hierarchy
    /// owned by root or a verified app-bundle / Homebrew prefix owner.
    public static func isBinarySafeToExecute(
        atPath path: String,
        requireRootOwned: Bool,
        requireElevatedSafe: Bool = false
    ) -> Bool {
        isBinarySafeToExecute(
            atPath: path,
            requireRootOwned: requireRootOwned,
            requireElevatedSafe: requireElevatedSafe,
            policy: .production
        )
    }

    internal static func isBinarySafeToExecute(
        atPath path: String,
        requireRootOwned: Bool,
        requireElevatedSafe: Bool,
        policy: ElevatedTrustPolicy
    ) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        var st = stat()
        guard stat(resolved, &st) == 0 else { return false }

        // Must be a regular file
        guard (st.st_mode & S_IFMT) == S_IFREG else { return false }

        // Must never be world-writable
        guard (st.st_mode & S_IWOTH) == 0 else { return false }

        if requireRootOwned {
            // Binary must be owned by root and not group- or world-writable
            guard hasStrictRootPermissions(st) else { return false }

            // Every ancestor directory must also be owned by root and not group- or world-writable
            var dirURL = URL(fileURLWithPath: resolved).deletingLastPathComponent()
            while true {
                var dirSt = stat()
                guard stat(dirURL.path, &dirSt) == 0 else { return false }
                guard hasStrictRootPermissions(dirSt) else { return false }
                if dirURL.path == "/" { break }
                let next = dirURL.deletingLastPathComponent()
                if next.path == dirURL.path { break }
                dirURL = next
            }
        } else if requireElevatedSafe {
            guard policy.trustedPrefixes.contains(where: { resolved.hasPrefix($0) }) else {
                return false
            }
            guard hasSafeElevatedPermissions(st) else { return false }

            let strictRootPrefix = policy.strictRootPrefixes.first(where: { resolved.hasPrefix($0) })
            let userOwnedPrefix = policy.userOwnedPrefixes.first(where: { resolved.hasPrefix($0) })

            var allowedInsideOwners: Set<uid_t> = [0]
            var prefixRootPath: String? = nil

            if let strictPrefix = strictRootPrefix {
                guard hasStrictRootPermissions(st) else { return false }
                prefixRootPath = String(strictPrefix.dropLast())
            } else if let userPrefix = userOwnedPrefix {
                let rootPath = String(userPrefix.dropLast())
                prefixRootPath = rootPath
                var rootSt = stat()
                guard stat(rootPath, &rootSt) == 0 else { return false }
                guard hasSafeElevatedPermissions(rootSt) else { return false }

                let candidateOwner: uid_t
                if rootSt.st_uid != 0 {
                    candidateOwner = rootSt.st_uid
                } else if st.st_uid != 0 {
                    // e.g. /usr/local is root-owned while /usr/local/Cellar is owned by the Homebrew user
                    candidateOwner = st.st_uid
                } else {
                    candidateOwner = 0
                }
                guard candidateOwner == 0 || isTrustedLocalOwner(candidateOwner) else { return false }
                allowedInsideOwners.insert(candidateOwner)
            }

            guard allowedInsideOwners.contains(st.st_uid) else { return false }

            var dirURL = URL(fileURLWithPath: resolved).deletingLastPathComponent()
            while true {
                var dirSt = stat()
                guard stat(dirURL.path, &dirSt) == 0 else { return false }
                guard hasSafeElevatedPermissions(dirSt) else { return false }

                let dirPath = dirURL.path
                let isInsidePrefix: Bool
                if let rootPath = prefixRootPath {
                    isInsidePrefix = (dirPath == rootPath || dirPath.hasPrefix(rootPath + "/"))
                } else {
                    isInsidePrefix = false
                }

                if strictRootPrefix != nil && isInsidePrefix {
                    guard hasStrictRootPermissions(dirSt) else { return false }
                } else if isInsidePrefix {
                    guard allowedInsideOwners.contains(dirSt.st_uid) else { return false }
                } else {
                    // Ancestors outside the prefix (e.g., /Applications, /opt, /usr, /) must be root-owned.
                    guard dirSt.st_uid == 0 else { return false }
                }

                if dirPath == policy.ancestorStopPath || dirPath == "/" { break }
                let next = dirURL.deletingLastPathComponent()
                if next.path == dirPath { break }
                dirURL = next
            }
        }

        return true
    }

    public static func isFuseTInstalled() -> Bool {
        let fm = FileManager.default
        let hasHeader = fm.fileExists(atPath: "/usr/local/include/fuse3/fuse.h") ||
                        fm.fileExists(atPath: "/usr/local/include/fuse/fuse.h")
        let hasLib = fm.fileExists(atPath: "/usr/local/lib/libfuse3.dylib") ||
                     fm.fileExists(atPath: "/usr/local/lib/libfuse-t.dylib")
        return hasHeader || hasLib
    }

    public static func isNativeFSKitRuntimeAvailable() -> Bool {
        if #available(macOS 15.4, *) {
            return true
        }
        return false
    }

    public enum FSKitExtensionState: String, Codable, Sendable {
        case unsupportedOS
        case missingBundle
        case notRegistered
        case registeredNeedsApproval
        case disabled
        case enabled
    }

    public struct FSKitExtensionStatus: Codable, Sendable {
        public let osSupported: Bool
        public let state: FSKitExtensionState
        public let bundlePath: String?
        public let registeredPath: String?
        public let summary: String

        public init(
            osSupported: Bool,
            state: FSKitExtensionState,
            bundlePath: String?,
            registeredPath: String?,
            summary: String
        ) {
            self.osSupported = osSupported
            self.state = state
            self.bundlePath = bundlePath
            self.registeredPath = registeredPath
            self.summary = summary
        }
    }

    public static let fskitExtensionBundleID = "com.cwmoriarty.montserrat.fskit"

    /// Discovers the packaged `MontserratFSKit.appex` extension bundle in ExtensionKit (`Contents/Extensions`)
    /// or legacy fallback locations.
    public static func findFSKitExtensionBundle() -> String? {
        var candidates: [String] = []
        let bundleURL = Bundle.main.bundleURL
        candidates.append(bundleURL.appendingPathComponent("Contents/Extensions/MontserratFSKit.appex").path)
        if let bundlePlugIns = Bundle.main.builtInPlugInsPath {
            candidates.append("\(bundlePlugIns)/MontserratFSKit.appex")
        }
        if let execDir = Bundle.main.executableURL?.resolvingSymlinksInPath().deletingLastPathComponent().path {
            candidates.append("\(execDir)/../Extensions/MontserratFSKit.appex")
            candidates.append("\(execDir)/../PlugIns/MontserratFSKit.appex")
            candidates.append("\(execDir)/../FSKit/MontserratFSKit.appex")
            candidates.append("\(execDir)/../share/montserrat/FSKit/MontserratFSKit.appex")
        }
        candidates.append(contentsOf: [
            "/Applications/Montserrat.app/Contents/Extensions/MontserratFSKit.appex",
            "/Applications/Montserrat.app/Contents/PlugIns/MontserratFSKit.appex",
            "/opt/homebrew/opt/montserrat/FSKit/MontserratFSKit.appex",
            "/opt/homebrew/opt/montserrat/share/montserrat/FSKit/MontserratFSKit.appex",
            "/opt/homebrew/share/montserrat/FSKit/MontserratFSKit.appex",
            "/usr/local/opt/montserrat/FSKit/MontserratFSKit.appex",
            "/usr/local/share/montserrat/FSKit/MontserratFSKit.appex"
        ])
        if geteuid() != 0 {
            let cwd = FileManager.default.currentDirectoryPath
            candidates.append("\(cwd)/dist/release/Montserrat.app/Contents/Extensions/MontserratFSKit.appex")
            candidates.append("\(cwd)/dist/FSKit/MontserratFSKit.appex")
        }
        let fm = FileManager.default
        return candidates.first { fm.fileExists(atPath: "\($0)/Contents/MacOS/MontserratFSKit") }
    }

    /// Ensures the bundled `MontserratFSKit.appex` is registered with macOS ExtensionKit (`pluginkit -a`)
    /// so it immediately appears in System Settings -> Login Items & Extensions -> File System Extensions
    /// on first launch without requiring manual Terminal commands.
    @discardableResult
    public static func registerFSKitExtensionIfNeeded() -> Bool {
        guard isNativeFSKitRuntimeAvailable(),
              let bundlePath = findFSKitExtensionBundle() else {
            return false
        }
        let current = inspectFSKitExtensionStatus()
        let canonicalBundle = URL(fileURLWithPath: bundlePath).resolvingSymlinksInPath().path
        let canonicalRegistered = current.registeredPath.map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
        }
        if current.state == .enabled && canonicalRegistered == canonicalBundle {
            return true
        }
        if current.state == .notRegistered || canonicalRegistered != canonicalBundle {
            let res = try? CommandRunner.run("/usr/bin/pluginkit", arguments: ["-a", bundlePath], timeout: 5.0)
            return res?.isSuccess == true
        }
        return true
    }

    /// Inspects macOS FSKit registration and enablement state for `com.cwmoriarty.montserrat.fskit`.
    /// Uses Apple's `FSClient` dynamically on macOS 15.4+ (without hard-linking `FSKit.framework`
    /// so binaries preserve macOS 13 deployment compatibility), with `pluginkit` fallback.
    public static func inspectFSKitExtensionStatus() -> FSKitExtensionStatus {
        guard isNativeFSKitRuntimeAvailable() else {
            return FSKitExtensionStatus(
                osSupported: false,
                state: .unsupportedOS,
                bundlePath: nil,
                registeredPath: nil,
                summary: "macOS 15.4 or later is required for native FSKit."
            )
        }

        let bundlePath = findFSKitExtensionBundle()

        // 1. Authoritative check via FSKit's FSClient (queries fskitd directly for real System Settings enablement).
        if let fsClientResult = queryFSClientModule(bundleID: fskitExtensionBundleID) {
            switch fsClientResult {
            case .found(let urlPath, let isEnabled):
                return FSKitExtensionStatus(
                    osSupported: true,
                    state: isEnabled ? .enabled : .registeredNeedsApproval,
                    bundlePath: bundlePath,
                    registeredPath: urlPath,
                    summary: isEnabled
                        ? "Native Apple FSKit extension is enabled."
                        : "FSKit extension is registered; enable Montserrat File System in System Settings -> Login Items & Extensions -> File System Extensions."
                )
            case .notInstalled:
                return FSKitExtensionStatus(
                    osSupported: true,
                    state: bundlePath == nil ? .missingBundle : .notRegistered,
                    bundlePath: bundlePath,
                    registeredPath: nil,
                    summary: bundlePath == nil
                        ? "MontserratFSKit.appex bundle not found."
                        : "Extension bundled but not registered with FSKit yet."
                )
            }
        }

        // 2. Fallback to pluginkit discovery if FSClient XPC is unavailable (e.g. headless CI session).
        guard let res = try? CommandRunner.run(
            "/usr/bin/pluginkit",
            arguments: ["-m", "-v", "-A", "-D", "-i", fskitExtensionBundleID],
            timeout: 5.0
        ) else {
            return FSKitExtensionStatus(
                osSupported: true,
                state: bundlePath == nil ? .missingBundle : .notRegistered,
                bundlePath: bundlePath,
                registeredPath: nil,
                summary: "Unable to query ExtensionKit via pluginkit."
            )
        }

        let lines = res.stdout.components(separatedBy: .newlines)
        guard let matchLine = lines.first(where: { $0.contains(fskitExtensionBundleID) }) else {
            return FSKitExtensionStatus(
                osSupported: true,
                state: bundlePath == nil ? .missingBundle : .notRegistered,
                bundlePath: bundlePath,
                registeredPath: nil,
                summary: bundlePath == nil
                    ? "MontserratFSKit.appex bundle not found."
                    : "Extension bundled but not registered with ExtensionKit yet."
            )
        }

        let registeredPath = matchLine.components(separatedBy: "\t").last?.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixChar = matchLine.first
        if prefixChar == "-" {
            return FSKitExtensionStatus(
                osSupported: true,
                state: .disabled,
                bundlePath: bundlePath,
                registeredPath: registeredPath,
                summary: "FSKit extension is disabled in System Settings."
            )
        }
        return FSKitExtensionStatus(
            osSupported: true,
            state: .registeredNeedsApproval,
            bundlePath: bundlePath,
            registeredPath: registeredPath,
            summary: "FSKit extension is registered; enable Montserrat File System in System Settings -> Login Items & Extensions -> File System Extensions."
        )
    }

    /// Opens the macOS File System Extensions pane in System Settings using `FSClient` when available.
    @discardableResult
    public static func openFileSystemExtensionsSettings() -> Bool {
        #if canImport(ObjectiveC)
        guard isNativeFSKitRuntimeAvailable(),
              let client = loadDynamicFSClient() else {
            return false
        }
        let openSel = NSSelectorFromString("openFileSystemExtensionsSettings")
        guard client.responds(to: openSel) else { return false }
        typealias OpenIMP = @convention(c) (AnyObject, Selector) -> ObjCBool
        guard let method = class_getInstanceMethod(object_getClass(client), openSel) else { return false }
        let imp = unsafeBitCast(method_getImplementation(method), to: OpenIMP.self)
        return imp(client, openSel).boolValue
        #else
        return false
        #endif
    }

    private enum FSClientLookupResult {
        case found(path: String?, enabled: Bool)
        case notInstalled
    }

    #if canImport(ObjectiveC)
    private static func loadDynamicFSClient() -> NSObject? {
        if NSClassFromString("FSClient") == nil {
            _ = Bundle(path: "/System/Library/Frameworks/FSKit.framework")?.load()
        }
        guard let cls = NSClassFromString("FSClient") as? NSObject.Type else { return nil }
        let sharedSel = NSSelectorFromString("sharedInstance")
        guard cls.responds(to: sharedSel),
              let unmanaged = cls.perform(sharedSel) else {
            return nil
        }
        return unmanaged.takeUnretainedValue() as? NSObject
    }

    private static func queryFSClientModule(bundleID: String) -> FSClientLookupResult? {
        guard let client = loadDynamicFSClient() else { return nil }
        let fetchSel = NSSelectorFromString("fetchInstalledExtensionsWithCompletionHandler:")
        guard client.responds(to: fetchSel),
              let method = class_getInstanceMethod(object_getClass(client), fetchSel) else {
            return nil
        }

        final class Box: @unchecked Sendable {
            var result: FSClientLookupResult?
        }
        let box = Box()
        let sem = DispatchSemaphore(value: 0)

        let completion: @convention(block) (NSArray?, NSError?) -> Void = { modules, error in
            defer { sem.signal() }
            guard error == nil, let modules else { return }
            for obj in modules {
                guard let mod = obj as? NSObject else { continue }
                guard let bid = mod.value(forKey: "bundleIdentifier") as? String, bid == bundleID else { continue }
                let url = mod.value(forKey: "url") as? URL
                let enabled = (mod.value(forKey: "enabled") as? Bool) ?? false
                box.result = .found(path: url?.path, enabled: enabled)
                return
            }
            box.result = .notInstalled
        }

        typealias FetchIMP = @convention(c) (AnyObject, Selector, AnyObject) -> Void
        let imp = unsafeBitCast(method_getImplementation(method), to: FetchIMP.self)
        imp(client, fetchSel, completion as AnyObject)

        guard sem.wait(timeout: .now() + 3.0) == .success else { return nil }
        return box.result
    }
    #else
    private static func queryFSClientModule(bundleID: String) -> FSClientLookupResult? { nil }
    #endif
}
