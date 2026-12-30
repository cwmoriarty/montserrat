import Foundation

public enum MontserratVersion {
    public static let current = "2.1.1"

    public static var runtimeVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? current
    }
}
