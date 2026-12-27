import Foundation

public enum MontserratVersion {
    public static let current = "2.0.0"

    public static var runtimeVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? current
    }
}
