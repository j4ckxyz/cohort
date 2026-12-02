import CohortUI
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        model?.miniChat.start()
        // Not left to the main window alone: the app can come back with only a chat's window, or none,
        // and then nothing connected, nothing notified, and every chat sat on "Connecting…".
        #if !COHORT_DEV_SEED
        model?.start()
        #endif
    }

    /// Like Mail and Messages: closing the window leaves Cohort running, so replies still notify you and
    /// the mini chat's shortcut still works. ⌘Q quits.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        model?.dockIconClicked(hasVisibleWindows: hasVisibleWindows) ?? true
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        guard let model, !model.agents.isEmpty else { return nil }
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "New Chat"), action: #selector(newChat), keyEquivalent: "").target = self
        menu.addItem(withTitle: String(localized: "Mini Chat"), action: #selector(miniChat), keyEquivalent: "").target = self
        return menu
    }

    @objc private func newChat() {
        model?.startNewChat()
        model?.showMainWindow()
    }

    @objc private func miniChat() { model?.miniChat.open() }
}

@main
struct CohortApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model: AppModel
    /// Created at launch so Sparkle can schedule its background checks.
    private let updater: Updater

    init() {
        Stability.install()
        let updater = Updater()
        let model = AppModel.live()
        model.updater = updater
        model.notifier = SystemNotifier { [weak model] in
            model?.selection = $0
            model?.showMainWindow()
        }
        self.updater = updater
        _model = State(initialValue: model)
        delegate.model = model
    }

    var body: some Scene {
        Window("Cohort", id: "main") {
            RootView()
                .environment(model)
                .task {
                    #if COHORT_DEV_SEED
                    await model.seedFromDevFileIfNeeded()
                    #endif
                    model.start()
                }
        }
        .keyboardShortcut("0", modifiers: .command)
        // Whatever was open last time: without the main window there's no way in but ⌘0.
        .defaultLaunchBehavior(.presented)
        .defaultSize(width: 1180, height: 760)
        .windowToolbarStyle(.unified)
        .commands { CohortCommands(model: model) }

        WindowGroup("Chat", id: "chat", for: SidebarItem.self) { $item in
            ChatWindow(item: item).environment(model)
        }
        .defaultSize(width: 560, height: 680)
        .windowToolbarStyle(.unified)
        // Only ever opened for a chat, never by itself.
        .defaultLaunchBehavior(.suppressed)
    }
}
