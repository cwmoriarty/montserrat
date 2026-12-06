import Foundation

public enum MountBackendPreference: String, Codable, Sendable {
    case auto = "auto"
    case fskit = "fskit"
    case fuseT = "fuse-t"
}

public struct MountRequest: Sendable {
    public let target: String
    public var extraDevices: [String]
    public var mountPoint: URL?
    public var readOnly: Bool
    public var backend: MountBackendPreference
    public var owner: (uid: UInt32, gid: UInt32)?
    public var allowUnclean: Bool
    public var autoRepair: Bool
    public var allowOther: Bool
    public var fakeroot: Bool
    public var enableHFSPlusReadWrite: Bool
    public var timeout: Double
    public var cacheSize: String
    public var noAtime: Bool
    public var suppressSpotlight: Bool

    public init(
        target: String,
        extraDevices: [String] = [],
        readOnly: Bool = false,
        mountPoint: URL? = nil,
        backend: MountBackendPreference = .auto,
        owner: (uid: UInt32, gid: UInt32)? = nil,
        allowUnclean: Bool = false,
        autoRepair: Bool = false,
        allowOther: Bool = false,
        fakeroot: Bool = false,
        enableHFSPlusReadWrite: Bool = false,
        timeout: Double = 30.0,
        cacheSize: String = "128M",
        noAtime: Bool = true,
        suppressSpotlight: Bool = true
    ) {
        self.target = target
        self.extraDevices = extraDevices
        self.readOnly = readOnly
        self.mountPoint = mountPoint
        self.backend = backend
        self.owner = owner
        self.allowUnclean = allowUnclean
        self.autoRepair = autoRepair
        self.allowOther = allowOther
        self.fakeroot = fakeroot
        self.enableHFSPlusReadWrite = enableHFSPlusReadWrite
        self.timeout = timeout
        self.cacheSize = cacheSize
        self.noAtime = noAtime
        self.suppressSpotlight = suppressSpotlight
    }
}
