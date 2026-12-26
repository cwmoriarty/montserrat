import Foundation

public struct ReleaseUpdate: Equatable, Sendable {
    public let version: String
    public let releaseURL: URL
    public let releaseNotes: String?

    public init(version: String, releaseURL: URL, releaseNotes: String? = nil) {
        self.version = version
        self.releaseURL = releaseURL
        self.releaseNotes = releaseNotes
    }
}

public enum UpdateChecker {
    public static let releasesAPIURL = URL(string: "https://api.github.com/repos/cwmoriarty/montserrat/releases/latest")!
    public static let trustedReleasePrefix = "https://github.com/cwmoriarty/montserrat/releases/"
    private static let lastCheckKey = "com.cwmoriarty.montserrat.updateCheck.lastDate"
    private static let cachedVersionKey = "com.cwmoriarty.montserrat.updateCheck.cachedVersion"
    private static let cachedURLKey = "com.cwmoriarty.montserrat.updateCheck.cachedURL"
    private static let throttleInterval: TimeInterval = 24 * 60 * 60

    private struct GitHubReleasePayload: Decodable {
        let tagName: String
        let htmlURL: String
        let draft: Bool?
        let prerelease: Bool?
        let body: String?

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case htmlURL = "html_url"
            case draft
            case prerelease
            case body
        }
    }

    /// Parses a clean semantic version string (`v1.7.3` or `1.7.3`) into `(major, minor, patch)`.
    /// Rejects pre-release tags (`-beta`, `-rc1`), build metadata, and non-numeric strings.
    public static func parseVersion(_ raw: String) -> (Int, Int, Int)? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("v") || trimmed.hasPrefix("V") {
            trimmed.removeFirst()
        }
        guard !trimmed.isEmpty,
              !trimmed.contains("-"),
              !trimmed.contains("+") else {
            return nil
        }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var nums: [Int] = []
        for part in parts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let val = Int(part),
                  val >= 0 else {
                return nil
            }
            nums.append(val)
        }
        return (nums[0], nums[1], nums.count == 3 ? nums[2] : 0)
    }

    /// Returns true strictly when `candidate` is a valid newer semantic version than `current`.
    public static func isNewerVersion(_ candidate: String, than current: String) -> Bool {
        guard let cand = parseVersion(candidate),
              let cur = parseVersion(current) else {
            return false
        }
        return cand > cur
    }

    /// Parses a GitHub Releases `/releases/latest` JSON payload and returns an update if newer and valid.
    public static func parseReleasePayload(
        _ data: Data,
        currentVersion: String = MontserratVersion.current
    ) -> ReleaseUpdate? {
        guard let payload = try? JSONDecoder().decode(GitHubReleasePayload.self, from: data) else {
            return nil
        }
        if payload.draft == true || payload.prerelease == true {
            return nil
        }
        guard isNewerVersion(payload.tagName, than: currentVersion) else {
            return nil
        }
        guard payload.htmlURL.hasPrefix(trustedReleasePrefix),
              let url = URL(string: payload.htmlURL) else {
            return nil
        }
        let cleanVersion = payload.tagName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "^[vV]", with: "", options: .regularExpression)
        return ReleaseUpdate(
            version: cleanVersion,
            releaseURL: url,
            releaseNotes: payload.body
        )
    }

    /// Performs a lightweight, non-blocking check against GitHub Releases (throttled to once every 24 hours).
    /// Fails silently when offline or unreachable and sends zero telemetry.
    public static func checkForUpdates(
        currentVersion: String = MontserratVersion.runtimeVersion,
        force: Bool = false,
        defaults: UserDefaults = .standard
    ) async -> ReleaseUpdate? {
        if !force,
           let lastCheck = defaults.object(forKey: lastCheckKey) as? Date,
           Date().timeIntervalSince(lastCheck) < throttleInterval {
            if let cachedVer = defaults.string(forKey: cachedVersionKey),
               let cachedURLStr = defaults.string(forKey: cachedURLKey),
               cachedURLStr.hasPrefix(trustedReleasePrefix),
               let cachedURL = URL(string: cachedURLStr),
               isNewerVersion(cachedVer, than: currentVersion) {
                return ReleaseUpdate(version: cachedVer, releaseURL: cachedURL)
            }
            return nil
        }

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5.0
        config.timeoutIntervalForResource = 8.0
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: releasesAPIURL)
        request.httpMethod = "GET"
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Montserrat/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            defaults.set(Date(), forKey: lastCheckKey)
            if let update = parseReleasePayload(data, currentVersion: currentVersion) {
                defaults.set(update.version, forKey: cachedVersionKey)
                defaults.set(update.releaseURL.absoluteString, forKey: cachedURLKey)
                return update
            } else {
                defaults.removeObject(forKey: cachedVersionKey)
                defaults.removeObject(forKey: cachedURLKey)
                return nil
            }
        } catch {
            return nil
        }
    }
}
