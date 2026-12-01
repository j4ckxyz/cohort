import HermesKit
import SwiftUI

public struct RootView: View {
    @Environment(AppModel.self) private var model

    public init() {}

    public var body: some View {
        @Bindable var model = model
        Group {
            if model.agents.isEmpty {
                WelcomeView()
                    .frame(minWidth: 640, minHeight: 560)
            } else {
                NavigationSplitView {
                    SidebarView()
                } detail: {
                    DetailView()
                }
                .inspector(isPresented: $model.showInspector) {
                    InspectorView()
                        .inspectorColumnWidth(min: 240, ideal: 280, max: 360)
                }
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button { model.startNewChat() } label: { Label("New Chat", systemImage: "square.and.pencil") }
                            .help("New Chat (⌘N)")
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Toggle(isOn: Binding(get: { model.appearance.hidePersonalInfo }, set: { model.appearance.hidePersonalInfo = $0 })) {
                            Label("Hide Personal Info", systemImage: model.appearance.hidePersonalInfo ? "eye.slash.fill" : "eye.slash")
                        }
                        .help(model.appearance.hidePersonalInfo
                              ? "Showing with personal info hidden. Click to show everything (⇧⌘H)"
                              : "Hide Personal Info for screenshots: names, contact details, addresses, servers and keys (⇧⌘H)")
                    }
                    ToolbarItem(placement: .primaryAction) {
                        Button { model.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
                            .help(model.showInspector ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)")
                    }
                }
                .frame(minWidth: 760, minHeight: 480)
            }
        }
        .redacted(reason: model.appearance.hidePersonalInfo ? .privacy : [])
        .animation(.smooth(duration: 0.2), value: model.appearance.hidePersonalInfo)
        .sheet(isPresented: $model.presentingAddAgent) { AddAgentSheet() }
        .sheet(isPresented: $model.presentingNewBot) { NewBotSheet() }
        .sheet(isPresented: $model.presentingHelp) { HelpView() }
        .alert(model.alert?.title ?? "", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }),
               presenting: model.alert) { _ in
            Button("OK") {}
        } message: { Text(model.shown($0.message)) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.becameActive() }
    }
}

public struct CohortCommands: Commands {
    let model: AppModel

    public init(model: AppModel) { self.model = model }

    public var body: some Commands {
        CommandGroup(after: .appInfo) {
            if let updater = model.updater {
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") { SettingsWindowController.show(model: model) }
                .keyboardShortcut(",")
        }
        CommandGroup(replacing: .newItem) {
            Button("New Chat") { model.startNewChat() }
                .keyboardShortcut("n")
                .disabled(model.agents.isEmpty)
            Button("New Bot…") { model.presentingNewBot = true }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model.botHosts.isEmpty)
        }
        SidebarCommands()
        InspectorCommands()
        CommandGroup(after: .sidebar) {
            Toggle("Hide Personal Info", isOn: Binding(get: { model.appearance.hidePersonalInfo },
                                                       set: { model.appearance.hidePersonalInfo = $0 }))
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Divider()
            Button("Refresh") { Task { await model.refreshAll() } }
                .keyboardShortcut("r")
            Button("Routines") {
                if let agent = model.agent(model.selection?.agentID) { model.showRoutines(agent) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.agent(model.selection?.agentID)?.server?.canListJobs != true)
        }
        CommandGroup(replacing: .help) {
            Button("Connecting to Hermes") { model.presentingHelp = true }
            Button("Copy Setup Prompt for Your Agent") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(SetupHelp.agentPrompt, forType: .string)
            }
        }
    }
}
