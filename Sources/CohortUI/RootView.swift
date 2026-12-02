import HermesKit
import SwiftUI

public struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var window = WindowState(isMain: true)

    public init() {}

    public var body: some View {
        @Bindable var model = model
        Group {
            if model.agents.isEmpty {
                WelcomeView()
                    .frame(minWidth: 640, minHeight: 560)
            } else {
                NavigationSplitView {
                    SidebarView().columnLimits(width: 290)
                } detail: {
                    DetailView(item: model.selection).columnLimits(width: 600)
                }
                .inspector(isPresented: $model.showInspector) {
                    InspectorView()
                        .columnLimits(width: 280)
                        .inspectorColumnWidth(min: 240, ideal: 280, max: 360)
                }
                // With an id, so View ▸ Customize Toolbar works.
                .toolbar(id: "main") {
                    ToolbarItem(id: "newChat", placement: .primaryAction) {
                        Button { model.startNewChat() } label: { Label("New Chat", systemImage: "square.and.pencil") }
                            .help("New Chat (⌘N)")
                    }
                    ToolbarItem(id: "hidePersonalInfo", placement: .primaryAction) {
                        Toggle(isOn: Binding(get: { model.appearance.hidePersonalInfo }, set: { model.appearance.hidePersonalInfo = $0 })) {
                            Label("Hide Personal Info", systemImage: model.appearance.hidePersonalInfo ? "eye.slash.fill" : "eye.slash")
                        }
                        .help(model.appearance.hidePersonalInfo
                              ? "Showing with personal info hidden. Click to show everything (⇧⌘H)"
                              : "Hide Personal Info for screenshots: names, contact details, addresses, servers and keys (⇧⌘H)")
                    }
                    ToolbarItem(id: "inspector", placement: .primaryAction) {
                        Button { model.showInspector.toggle() } label: { Label("Inspector", systemImage: "sidebar.right") }
                            .help(model.showInspector ? "Hide Inspector (⌥⌘I)" : "Show Inspector (⌥⌘I)")
                    }
                }
                .frame(minWidth: 760, minHeight: 480)
            }
        }
        .cohortWindow(model.appearance)
        .redacted(reason: model.appearance.hidePersonalInfo ? .privacy : [])
        .animation(.smooth(duration: 0.2), value: model.appearance.hidePersonalInfo)
        .chatDialogs(window)
        .onDisappear { model.mainWindowOpen = false }
        .onAppear {
            model.mainWindowOpen = true
            model.becameActive()
            model.showMainWindow = {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            model.canShowMainWindow = true
        }
        .sheet(isPresented: $model.presentingAddServer) { AddServerSheet() }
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

    /// It may be closed, or behind another.
    private func inMainWindow(_ action: () -> Void) {
        action()
        model.showMainWindow()
    }

    public var body: some Commands {
        TextEditingCommands()
        ToolbarCommands()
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
            Button("New Chat") { inMainWindow { model.startNewChat() } }
                .keyboardShortcut("n")
                .disabled(model.agents.isEmpty)
            Button("Mini Chat") { model.miniChat.open() }
                .disabled(model.agents.isEmpty)
            Button("New Bot…") { inMainWindow { model.presentingNewBot = true } }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .disabled(model.botHosts.isEmpty)
            Divider()
            Button("Add Server…") { inMainWindow { model.presentingAddServer = true } }
                .disabled(model.agents.isEmpty)   // the welcome screen is the form
        }
        SidebarCommands()
        ChatCommands(model: model)
        CommandGroup(after: .sidebar) {
            // Not InspectorCommands: its item stays off, as the inspector only exists once you're signed in.
            Button(model.showInspector && !model.agents.isEmpty ? "Hide Inspector" : "Show Inspector") { model.showInspector.toggle() }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(model.agents.isEmpty)
            Divider()
            Toggle("Hide Personal Info", isOn: Binding(get: { model.appearance.hidePersonalInfo },
                                                       set: { model.appearance.hidePersonalInfo = $0 }))
                .keyboardShortcut("h", modifiers: [.command, .shift])
            Toggle("Show Scheduled & Sub-Agent Runs", isOn: Binding(get: { model.showAutomatedRuns }, set: { model.showAutomatedRuns = $0 }))
            Divider()
            Button("Refresh") { Task { await model.refreshAll() } }
                .keyboardShortcut("r")
            Button("Routines") {
                if let agent = model.agent(model.selection?.agentID) { inMainWindow { model.showRoutines(agent) } }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(model.agent(model.selection?.agentID)?.server?.canListJobs != true)
        }
        CommandGroup(replacing: .help) {
            Button("Connecting to Hermes") { inMainWindow { model.presentingHelp = true } }
            Button("Copy Setup Prompt for Your Agent") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(SetupHelp.agentPrompt, forType: .string)
            }
        }
    }
}
