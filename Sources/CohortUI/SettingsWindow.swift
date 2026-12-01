import AppKit
import HermesKit
import SwiftUI

public enum SettingsTab: String, CaseIterable, Identifiable {
    case general, appearance, advanced

    public var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .general: "General"
        case .appearance: "Appearance"
        case .advanced: "Advanced"
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape.fill"
        case .appearance: "paintbrush.fill"
        case .advanced: "slider.horizontal.3"
        }
    }

    var tint: Color {
        switch self {
        case .general: .gray
        case .appearance: .blue
        case .advanced: .indigo
        }
    }
}

@Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()
    var selectedTab: SettingsTab? = .general
    private init() {}
}

/// Settings in an AppKit-created window: `.fullSizeContentView` must be set at creation for the
/// macOS 26 Liquid Glass chrome, which a SwiftUI `Settings` scene doesn't expose.
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: SettingsWindowController?

    public static func show(tab: SettingsTab? = nil, model: AppModel) {
        if let tab { SettingsNavigation.shared.selectedTab = tab }
        if shared == nil { shared = SettingsWindowController(model: model) }
        shared?.showWindow(nil)
    }

    private init(model: AppModel) {
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: CGSize(width: 720, height: 560)),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        super.init(window: window)
        window.title = String(localized: "Settings")
        window.toolbarStyle = .automatic
        window.setFrameAutosaveName("SettingsWindow")
        window.minSize = NSSize(width: 640, height: 480)
        window.center()
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: SettingsView().environment(model))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    public override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    public func windowWillClose(_ notification: Notification) {
        Self.shared = nil
    }
}

public struct SettingsView: View {
    @State private var navigation = SettingsNavigation.shared

    public init(tab: SettingsTab? = nil) {
        if let tab { SettingsNavigation.shared.selectedTab = tab }
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: $navigation.selectedTab) {
                ForEach(SettingsTab.allCases) { tab in
                    Label {
                        Text(tab.title)
                    } icon: {
                        GlassSymbol(systemName: tab.systemImage, tint: tab.tint, size: 20, squircle: true)
                    }
                    .tag(tab)
                }
            }
            .listStyle(.sidebar)
            .scrollEdgeEffectStyle(.soft, for: .all)
            .navigationSplitViewColumnWidth(min: 190, ideal: 190, max: 190)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            Group {
                switch navigation.selectedTab ?? .general {
                case .general: GeneralSettingsPane()
                case .appearance: AppearanceSettingsPane()
                case .advanced: AdvancedSettingsPane()
                }
            }
            .navigationTitle((navigation.selectedTab ?? .general).title)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 640, minHeight: 480)
    }
}

private extension View {
    func settingsPane() -> some View {
        formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 8, for: .scrollContent)
    }
}

// MARK: - General

struct GeneralSettingsPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        @Bindable var appearance = model.appearance
        Form {
            Section("Sidebar") {
                Toggle(isOn: $model.showAutomatedRuns) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show scheduled and sub-agent runs")
                        Text("Hermes records every routine run and delegated sub-agent as its own session. Cohort hides them so only your conversations are listed. Each routine’s runs are always available under Routines.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Links & Media") {
                Toggle(isOn: $appearance.showLinkIcons) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show website icons next to links")
                        Text("Icons are downloaded from each linked website, the same way a browser does. Off by default: a message could name an address chosen to tell that site something.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $appearance.loadWebMedia) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Show images and videos from the web")
                        Text("Off, each one waits for a click. On, they’re fetched from those websites as soon as a message shows, so a message your agent was tricked into writing could leak information through the address.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Replies") {
                Toggle(isOn: $appearance.backgroundReplies) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Keep replies going in the background")
                        Text("Your agent finishes a reply on the server even if you switch chats, lose your connection or quit Cohort. With an API key, Hermes doesn’t send pictures your agent attaches with these replies, so those show as files. Turn this off to see them inline, with replies stopping if Cohort quits. When you’re signed in with a username and password, replies always keep going and pictures show.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Notifications") {
                Toggle(isOn: Binding(get: { appearance.notifications }, set: { appearance.notifications = $0; model.updateBadge() })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Notify me about new messages")
                        Text("For chats you aren’t looking at, and when an agent needs an answer. The Dock icon counts unread chats. While Hide Personal Info is on, notifications don’t show what was said.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Section("Updates") {
                LabeledContent("New messages") {
                    Text(model.agents.contains { $0.account.signIn == nil } ? "Checked every few seconds while Cohort is open" : "Announced by your server as they arrive")
                        .foregroundStyle(.secondary)
                }
            }
            SoftwareUpdateSection()
        }
        .settingsPane()
    }
}

/// Cohort's own updates, from its GitHub releases.
private struct SoftwareUpdateSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section("Software Update") {
            LabeledContent("Version") {
                Text(Bundle.main.versionDescription).foregroundStyle(.secondary).textSelection(.enabled)
            }
            if let updater = model.updater {
                Toggle(isOn: Binding(get: { updater.automaticallyChecksForUpdates },
                                     set: { updater.automaticallyChecksForUpdates = $0 })) {
                    Text("Check for updates automatically")
                }
                Toggle(isOn: Binding(get: { updater.automaticallyDownloadsUpdates },
                                     set: { updater.automaticallyDownloadsUpdates = $0 })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Download and install updates automatically")
                        Text("Updates install when you quit Cohort.").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(!updater.automaticallyChecksForUpdates)
                LabeledContent {
                    Button("Check Now") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Releases come from GitHub")
                        Text(updater.lastUpdateCheckDate.map { "Last checked \($0.formatted(.relative(presentation: .named)))" }
                             ?? (updater.canCheckForUpdates ? "Not checked yet" : "Development builds don’t update"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }
}

// MARK: - Appearance

struct AppearanceSettingsPane: View {
    @Environment(AppModel.self) private var model
    @State private var pickingImage = false

    private var previewTint: Color { model.agents.first?.tint ?? AgentAvatar.hermesColor(profile: nil) }

    var body: some View {
        @Bindable var appearance = model.appearance
        Form {
            Section {
                ThemePreview(tint: previewTint)
                    .frame(height: 150)
                    .listRowInsets(EdgeInsets())
            }

            Section("Your Messages") {
                LabeledContent("Bubble colour") {
                    HStack(spacing: 8) {
                        ForEach(BubbleColor.allCases) { color in
                            Swatch(color: color, tint: previewTint, selected: appearance.bubbleColor == color) {
                                appearance.bubbleColor = color
                            }
                        }
                    }
                }
                Text(appearance.bubbleColor == .bot
                     ? "Each chat uses that bot’s colour, as set on your Hermes server."
                     : appearance.bubbleColor.title)
                    .font(.caption).foregroundStyle(.secondary)
            }

            Section("Chat Background") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92, maximum: 120), spacing: 12)], spacing: 12) {
                    ForEach(ChatBackground.presets) { style in
                        BackgroundTile(title: style.title, selected: appearance.background == style) {
                            ChatBackdrop(style: style, image: nil, tint: previewTint, dim: 0)
                        } action: {
                            appearance.background = style
                        }
                    }
                    BackgroundTile(title: String(localized: "Custom…"), selected: appearance.background == .custom) {
                        if let image = appearance.customImage {
                            Image(nsImage: image).resizable().scaledToFill()
                        } else {
                            ZStack {
                                Color(nsColor: .controlBackgroundColor)
                                Image(systemName: "photo.badge.plus").font(.title2).foregroundStyle(.secondary)
                            }
                        }
                    } action: {
                        if appearance.customImage != nil && appearance.background != .custom {
                            appearance.background = .custom
                        } else {
                            pickingImage = true
                        }
                    }
                }
                .padding(.vertical, 4)
                if appearance.background != .none {
                    LabeledContent("Dim") {
                        HStack(spacing: 12) {
                            Slider(value: $appearance.backgroundDim, in: 0...0.9).frame(width: 200)
                            Text(appearance.backgroundDim, format: .percent.precision(.fractionLength(0)))
                                .monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                        }
                    }
                }
                if appearance.customImage != nil {
                    Button("Choose Another Image…") { pickingImage = true }
                }
            }
        }
        .settingsPane()
        .fileImporter(isPresented: $pickingImage, allowedContentTypes: [.image]) { result in
            if case .success(let url) = result { appearance.setCustomBackground(from: url) }
        }
    }
}

private struct Swatch: View {
    let color: BubbleColor
    let tint: Color
    let selected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if color == .bot {
                    Circle()
                        .fill(AngularGradient(colors: [.purple, .blue, .teal, .green, .orange, .pink, .purple], center: .center))
                        .frame(width: 22, height: 22)
                        .glassEffect(.clear, in: .circle)
                } else {
                    Color.clear.glassIcon(color.color(bot: tint), in: Circle(), size: 22, shadow: false)
                }
            }
                .overlay {
                    if selected { Circle().fill(.white).frame(width: 7, height: 7).shadow(radius: 0.5) }
                }
                .padding(2)
                .overlay { if selected { Circle().strokeBorder(color.color(bot: tint).opacity(0.5), lineWidth: 2) } }
        }
        .buttonStyle(.plain)
        .help(color.title)
        .accessibilityLabel(color.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct BackgroundTile<Content: View>: View {
    let title: String
    let selected: Bool
    @ViewBuilder var content: Content
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                content
                    .frame(height: 58)
                    .frame(maxWidth: .infinity)
                    .clipShape(.rect(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(selected ? AnyShapeStyle(.tint) : AnyShapeStyle(.separator), lineWidth: selected ? 2.5 : 0.5)
                    }
                Text(title).font(.caption).foregroundStyle(selected ? .primary : .secondary).lineLimit(1)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A tiny chat drawn with the current theme.
private struct ThemePreview: View {
    @Environment(AppModel.self) private var model
    let tint: Color

    var body: some View {
        let theme = model.appearance
        let fill = theme.userBubble(bot: tint)
        ZStack {
            ChatBackdrop(style: theme.background, image: theme.customImage, tint: tint, dim: theme.backgroundDim)
            VStack(spacing: 8) {
                HStack {
                    Spacer()
                    Text("Can you check the surf for tomorrow?")
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .foregroundStyle(theme.bubbleColor.prefersDarkText ? .black : .white)
                        .background(fill.gradient, in: .rect(cornerRadius: 16, style: .continuous))
                }
                HStack {
                    Text("Clean 3–4 ft at 7am, offshore wind 🏄")
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(theme.hasBackground ? AnyShapeStyle(.regularMaterial) : AnyShapeStyle(.fill.secondary),
                                    in: .rect(cornerRadius: 16, style: .continuous))
                    Spacer()
                }
            }
            .font(.callout)
            .padding(16)
        }
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
        .accessibilityHidden(true)
    }
}

// MARK: - Advanced

struct AdvancedSettingsPane: View {
    @Environment(AppModel.self) private var model
    @State private var connecting = false
    @State private var helping = false
    @State private var removing: AgentState?

    var body: some View {
        Form {
            Section {
                ForEach(model.agents) { agent in
                    HStack(spacing: 10) {
                        AgentAvatar(agent: agent, size: 26)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(agent.displayName)
                            Text(agent.account.endpoint.displayHost + " · " + (agent.account.endpoint.profile ?? "default"))
                                .privacySensitive()
                                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                        }
                        Spacer()
                        status(agent)
                        Button(role: .destructive) { removing = agent } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless)
                            .help("Remove from Cohort")
                    }
                }
            } header: {
                Text("Bots")
            } footer: {
                Text("Cohort finds the bots on your server automatically. Removing one only forgets it on this Mac.")
                    .foregroundStyle(.secondary)
            }

            Section {
                LabeledContent {
                    Button("Connect…") { connecting = true }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Another server or profile")
                        Text("Sign in to a Hermes server, or connect with an API key.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                LabeledContent {
                    Button("Setup Help…") { helping = true }
                } label: {
                    Text("Setting up Hermes for Cohort")
                }
            } header: {
                Text("Connections")
            }
        }
        .settingsPane()
        .sheet(isPresented: $connecting) { AddAgentSheet() }
        .sheet(isPresented: $helping) { HelpView() }
        .confirmationDialog("Remove “\(removing?.displayName ?? "")” from Cohort?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { agent in
            Button("Remove", role: .destructive) { model.removeAgent(agent) }
        } message: { _ in
            Text("The bot and its chats stay on your Hermes server.")
        }
    }

    @ViewBuilder private func status(_ agent: AgentState) -> some View {
        if agent.needsSignIn {
            Label("Signed out", systemImage: "lock.fill").labelStyle(.titleAndIcon).font(.caption).foregroundStyle(.secondary)
        } else if agent.needsKey {
            Label("Needs key", systemImage: "lock.fill").labelStyle(.titleAndIcon).font(.caption).foregroundStyle(.secondary)
        } else if agent.connection.error != nil {
            Label("Offline", systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
        } else if let v = agent.server?.version {
            Text("Hermes \(v)").font(.caption).foregroundStyle(.secondary)
        }
    }
}
