import CohortUI
import Combine
import Foundation
import Observation
import Sparkle

/// Sparkle, fed by the appcast each GitHub release publishes (`SUFeedURL` in Info.plist).
///
/// Updates are EdDSA-signed zips. The app is sandboxed, so Sparkle installs through its installer
/// XPC service (`SUEnableInstallerLauncherService` plus the `-spks`/`-spki` mach-lookup entitlements).
/// Debug builds never check: they'd "update" a development build to the last release.
@Observable
final class Updater: SoftwareUpdater {
    private(set) var canCheckForUpdates = false
    private(set) var lastUpdateCheckDate: Date?

    @ObservationIgnored private let controller: SPUStandardUpdaterController
    @ObservationIgnored private var observers: Set<AnyCancellable> = []

    init() {
        #if DEBUG
        let start = false
        #else
        let start = Bundle.main.infoDictionary?["SUFeedURL"] != nil
        #endif
        controller = SPUStandardUpdaterController(startingUpdater: start, updaterDelegate: nil, userDriverDelegate: nil)
        guard start else { return }
        let updater = controller.updater
        updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main)
            .sink { [weak self] value in MainActor.assumeIsolated { self?.canCheckForUpdates = value } }
            .store(in: &observers)
        updater.publisher(for: \.lastUpdateCheckDate)
            .receive(on: RunLoop.main)
            .sink { [weak self] value in MainActor.assumeIsolated { self?.lastUpdateCheckDate = value } }
            .store(in: &observers)
    }

    var automaticallyChecksForUpdates: Bool {
        get { access(keyPath: \.automaticallyChecksForUpdates); return controller.updater.automaticallyChecksForUpdates }
        set { withMutation(keyPath: \.automaticallyChecksForUpdates) { controller.updater.automaticallyChecksForUpdates = newValue } }
    }

    var automaticallyDownloadsUpdates: Bool {
        get { access(keyPath: \.automaticallyDownloadsUpdates); return controller.updater.automaticallyDownloadsUpdates }
        set { withMutation(keyPath: \.automaticallyDownloadsUpdates) { controller.updater.automaticallyDownloadsUpdates = newValue } }
    }

    func checkForUpdates() {
        guard canCheckForUpdates else { return }
        controller.checkForUpdates(nil)
    }
}
