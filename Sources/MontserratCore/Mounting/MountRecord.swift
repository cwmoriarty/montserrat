import Foundation

public struct MountRecord: Codable, Sendable, Identifiable, Equatable {
    public var id: String { bsdName ?? source }
    public let source: String
    public let bsdName: String?
    public let wholeDiskBSDName: String?
    public let memberBSDNames: [String]
    public let memberWholeDiskBSDNames: [String]
    public let mountPoint: String
    public let fileSystem: FileSystemKind
    public let engine: String
    public let enginePath: String
    public let pid: Int32
    public let readOnly: Bool
    public let volumeName: String
    public let logFile: String
    public let createdMountPoint: Bool
    public let mountedAt: Date

    public init(
        source: String,
        bsdName: String?,
        wholeDiskBSDName: String?,
        memberBSDNames: [String]? = nil,
        memberWholeDiskBSDNames: [String]? = nil,
        mountPoint: String,
        fileSystem: FileSystemKind,
        engine: String,
        enginePath: String,
        pid: Int32,
        readOnly: Bool,
        volumeName: String,
        logFile: String,
        createdMountPoint: Bool,
        mountedAt: Date = Date()
    ) {
        self.source = source
        self.bsdName = bsdName
        self.wholeDiskBSDName = wholeDiskBSDName
        let resolvedMembers: [String]
        if let memberBSDNames, !memberBSDNames.isEmpty {
            resolvedMembers = memberBSDNames
        } else {
            resolvedMembers = Self.deriveMemberBSDNames(source: source, primaryBSDName: bsdName)
        }
        self.memberBSDNames = resolvedMembers

        let resolvedWholeDisks: [String]
        if let memberWholeDiskBSDNames, !memberWholeDiskBSDNames.isEmpty {
            resolvedWholeDisks = memberWholeDiskBSDNames
        } else {
            resolvedWholeDisks = Self.deriveMemberWholeDiskBSDNames(
                memberBSDNames: resolvedMembers,
                primaryWholeDiskBSDName: wholeDiskBSDName
            )
        }
        self.memberWholeDiskBSDNames = resolvedWholeDisks
        self.mountPoint = mountPoint
        self.fileSystem = fileSystem
        self.engine = engine
        self.enginePath = enginePath
        self.pid = pid
        self.readOnly = readOnly
        self.volumeName = volumeName
        self.logFile = logFile
        self.createdMountPoint = createdMountPoint
        self.mountedAt = mountedAt
    }

    private enum CodingKeys: String, CodingKey {
        case source, bsdName, wholeDiskBSDName, memberBSDNames, memberWholeDiskBSDNames
        case mountPoint, fileSystem, engine, enginePath, pid, readOnly
        case volumeName, logFile, createdMountPoint, mountedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(String.self, forKey: .source)
        bsdName = try c.decodeIfPresent(String.self, forKey: .bsdName)
        wholeDiskBSDName = try c.decodeIfPresent(String.self, forKey: .wholeDiskBSDName)
        let decodedMembers = try c.decodeIfPresent([String].self, forKey: .memberBSDNames)
        if let decodedMembers, !decodedMembers.isEmpty {
            memberBSDNames = decodedMembers
        } else {
            memberBSDNames = Self.deriveMemberBSDNames(source: source, primaryBSDName: bsdName)
        }
        let decodedWholeDisks = try c.decodeIfPresent([String].self, forKey: .memberWholeDiskBSDNames)
        if let decodedWholeDisks, !decodedWholeDisks.isEmpty {
            memberWholeDiskBSDNames = decodedWholeDisks
        } else {
            memberWholeDiskBSDNames = Self.deriveMemberWholeDiskBSDNames(
                memberBSDNames: memberBSDNames,
                primaryWholeDiskBSDName: wholeDiskBSDName
            )
        }
        mountPoint = try c.decode(String.self, forKey: .mountPoint)
        fileSystem = try c.decode(FileSystemKind.self, forKey: .fileSystem)
        engine = try c.decode(String.self, forKey: .engine)
        enginePath = try c.decode(String.self, forKey: .enginePath)
        pid = try c.decode(Int32.self, forKey: .pid)
        readOnly = try c.decode(Bool.self, forKey: .readOnly)
        volumeName = try c.decode(String.self, forKey: .volumeName)
        logFile = try c.decode(String.self, forKey: .logFile)
        createdMountPoint = try c.decode(Bool.self, forKey: .createdMountPoint)
        mountedAt = try c.decode(Date.self, forKey: .mountedAt)
    }

    private static func deriveMemberBSDNames(source: String, primaryBSDName: String?) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        if let primary = primaryBSDName, !primary.isEmpty {
            let clean = DiskProbe.cleanBSDName(primary)
            if seen.insert(clean).inserted {
                result.append(clean)
            }
        }
        let parts: [String]
        if source.contains(",") && !FileManager.default.fileExists(atPath: source) {
            parts = source.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        } else {
            parts = [source]
        }
        for part in parts where !part.isEmpty {
            let clean = DiskProbe.cleanBSDName(part)
            if DiskProbe.isBareBSDDeviceName(clean), seen.insert(clean).inserted {
                result.append(clean)
            }
        }
        return result
    }

    private static func deriveMemberWholeDiskBSDNames(memberBSDNames: [String], primaryWholeDiskBSDName: String?) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        if let whole = primaryWholeDiskBSDName, !whole.isEmpty {
            let clean = DiskProbe.cleanBSDName(whole)
            if seen.insert(clean).inserted {
                result.append(clean)
            }
        }
        for member in memberBSDNames {
            let whole = DiskProbe.extractWholeDiskBSDName(member)
            if !whole.isEmpty, seen.insert(whole).inserted {
                result.append(whole)
            }
        }
        return result
    }

    /// Returns true if `target` (path or BSD name) matches the primary source or any secondary pool member.
    public func matchesDevice(_ target: String) -> Bool {
        if source == target { return true }
        let cleanBsd = DiskProbe.cleanBSDName(target)
        if let bsdName, bsdName == cleanBsd { return true }
        if memberBSDNames.contains(cleanBsd) { return true }
        if DiskProbe.cleanBSDName(source) == cleanBsd { return true }
        if source.contains(",") {
            for part in source.split(separator: ",") {
                let p = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if p == target || DiskProbe.cleanBSDName(p) == cleanBsd {
                    return true
                }
            }
        }
        return false
    }

    /// Returns true if `bsdName` matches any member partition or any parent whole disk of this mount.
    public func matchesDiskOrMember(bsdName rawBsd: String) -> Bool {
        let cleanBsd = DiskProbe.cleanBSDName(rawBsd)
        if bsdName == cleanBsd || wholeDiskBSDName == cleanBsd { return true }
        if memberBSDNames.contains(cleanBsd) || memberWholeDiskBSDNames.contains(cleanBsd) { return true }
        return matchesDevice(cleanBsd)
    }
}
