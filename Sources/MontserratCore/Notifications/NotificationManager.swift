import Foundation
import UserNotifications

public enum NotificationEventType: Sendable {
    case volumeMounted(volume: String, fsKind: String, mountPoint: String)
    case volumeUnmounted(volume: String)
    case volumeDetected(volume: String, fsKind: String)
    case mountFailed(volume: String, error: String)
    case repairCompleted(volume: String, success: Bool, details: String)
    case formatCompleted(volume: String, fsKind: String)

    public var title: String {
        switch self {
        case .volumeMounted:
            return "Volume Mounted"
        case .volumeUnmounted:
            return "Volume Unmounted"
        case .volumeDetected:
            return "Filesystem Detected"
        case .mountFailed:
            return "Mount Failed"
        case .repairCompleted(_, let success, _):
            return success ? "Repair Succeeded" : "Repair Warnings"
        case .formatCompleted:
            return "Format Complete"
        }
    }

    public var body: String {
        switch self {
        case .volumeMounted(let volume, let fsKind, let mountPoint):
            return "\(volume) (\(fsKind)) mounted at \(mountPoint)"
        case .volumeUnmounted(let volume):
            return "\(volume) safely detached"
        case .volumeDetected(let volume, let fsKind):
            return "\(volume) contains \(fsKind) filesystem"
        case .mountFailed(let volume, let error):
            return "\(volume): \(error)"
        case .repairCompleted(let volume, let success, let details):
            let summary = success ? "Filesystem is clean" : "Issues detected"
            return "\(volume): \(summary). \(details.prefix(100))"
        case .formatCompleted(let volume, let fsKind):
            return "\(volume) formatted as \(fsKind)"
        }
    }
}

public final class NotificationManager: @unchecked Sendable {
    public static let shared = NotificationManager()

    private let center: UNUserNotificationCenter?
    private static let appleScriptQueue = DispatchQueue(label: "com.cwmoriarty.montserrat.notifications", qos: .utility)

    private init() {
        if Bundle.main.bundleIdentifier != nil {
            self.center = UNUserNotificationCenter.current()
        } else {
            self.center = nil
        }
    }

    public func requestAuthorization() {
        guard let center = self.center else { return }
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    public func post(event: NotificationEventType) {
        if let center = self.center {
            let content = UNMutableNotificationContent()
            content.title = event.title
            content.body = event.body
            content.sound = .default

            let request = UNNotificationRequest(
                identifier: UUID().uuidString,
                content: content,
                trigger: nil
            )

            center.add(request) { error in
                if error != nil {
                    Self.dispatchViaAppleScript(title: event.title, body: event.body)
                }
            }
        } else {
            Self.dispatchViaAppleScript(title: event.title, body: event.body)
        }
    }

    internal static func appleScriptArguments(title: String, body: String) -> [String] {
        let sanitizedTitle = title
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let sanitizedBody = body
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
        let script = """
        on run argv
            display notification (item 2 of argv) with title (item 1 of argv) subtitle "Montserrat"
        end run
        """
        return ["-e", script, sanitizedTitle, sanitizedBody]
    }

    private static func dispatchViaAppleScript(title: String, body: String) {
        // Root LaunchDaemons have no Aqua GUI session; never spawn osascript as root.
        guard !PrivilegeManager.isRoot else { return }
        let args = appleScriptArguments(title: title, body: body)
        appleScriptQueue.async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = args
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                process.waitUntilExit()
            } catch {
                // Best-effort notification delivery
            }
        }
    }
}
