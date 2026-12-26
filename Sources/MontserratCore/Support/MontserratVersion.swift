import Foundation

public enum MontserratVersion {
    public static let current = "1.7.3"

    public static var runtimeVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? current
    }
}
