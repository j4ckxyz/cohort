import Foundation

/// App updates, as Settings and the menu see them. The app target implements this with Sparkle;
/// the UI library doesn't link Sparkle, so previews and the snapshot tool run without it.
@MainActor
public protocol SoftwareUpdater: AnyObject {
    /// False while a check is already running (or in debug builds, which never update).
    var canCheckForUpdates: Bool { get }
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    var lastUpdateCheckDate: Date? { get }
    func checkForUpdates()
}

public extension Bundle {
    /// "0.2.0 (2000)" from the app's Info.plist.
    var versionDescription: String {
        let version = infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
        let build = infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(version) (\(build))"
    }
}
