import AppKit
import HermesKit
import SwiftUI

public enum SettingsTab: String, CaseIterable, Identifiable {
    case general, servers, appearance, privacy

    public var id: Self { self }

    var title: String {
        switch self {
        case .general: String(localized: "General")
        case .servers: String(localized: "Servers")
        case .appearance: String(localized: "Appearance")
        case .privacy: String(localized: "Privacy")
        }
    }

    var systemImage: String {
        switch self {
        case .general: "gearshape.fill"
        case .servers: "server.rack"
        case .appearance: "paintbrush.fill"
        case .privacy: "hand.raised.fill"
        }
    }

    var tint: Color {
        switch self {
        case .general: .gray
        case .servers: .indigo
        case .appearance: .blue
        case .privacy: .teal
        }
    }
}

@Observable
final class SettingsNavigation {
    static let shared = SettingsNavigation()
    var selectedTab = SettingsTab.general
    private init() {}
}

/// Settings in an AppKit-created window: `.fullSizeContentView` must be set at creation for the
/// macOS 26 Liquid Glass chrome, which a SwiftUI `Settings` scene doesn't expose.
public final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private static var shared: SettingsWindowController?
    private static let tabKey = "settingsTab", frameName = "SettingsWindow"

    /// Opens on `tab`, or else the pane you last looked at.
    public static func show(tab: SettingsTab? = nil, model: AppModel) {
        let last = shared == nil ? model.defaults.string(forKey: tabKey).flatMap(SettingsTab.init) : nil
        if let tab = tab ?? last { SettingsNavigation.shared.selectedTab = tab }
        if shared == nil { shared = SettingsWindowController(model: model) }
        shared?.showWindow(nil)
    }

    init(model: AppModel) {
        // Like System Settings: closable, as tall as you like, never minimised or zoomed.
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: CGSize(width: 720, height: 560)),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        super.init(window: window)
        window.toolbarStyle = .automatic
        window.collectionBehavior = [.fullScreenNone, .fullScreenDisallowsTiling]
        let root = SettingsView { [weak window] tab in
            window?.title = tab.title
            model.defaults.set(tab.rawValue, forKey: Self.tabKey)
        }
        let content = NSHostingController(rootView: root.environment(model))
        content.sizingOptions = []
        window.contentViewController = content
        window.title = SettingsNavigation.shared.selectedTab.title
        window.setContentSize(NSSize(width: 720, height: 560))
        window.contentMinSize = NSSize(width: 720, height: 420)
        window.contentMaxSize = NSSize(width: 720, height: 2_000)
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        if !window.setFrameUsingName(Self.frameName) { window.center() }
        window.setFrameAutosaveName(Self.frameName)
        window.delegate = self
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
    @Environment(AppModel.self) private var model
    @State private var navigation = SettingsNavigation.shared
    private let onTab: (SettingsTab) -> Void

    public init(tab: SettingsTab? = nil, onTab: @escaping (SettingsTab) -> Void = { _ in }) {
        if let tab { SettingsNavigation.shared.selectedTab = tab }
        self.onTab = onTab
    }

    public var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            // A click on empty space can't leave no pane selected.
            List(selection: Binding(get: { navigation.selectedTab as SettingsTab? }, set: { if let tab = $0 { navigation.selectedTab = tab } })) {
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
                switch navigation.selectedTab {
                case .general: GeneralSettingsPane()
                case .servers: ServersSettingsPane()
                case .appearance: AppearanceSettingsPane()
                case .privacy: PrivacySettingsPane()
                }
            }
            .navigationTitle(navigation.selectedTab.title)
            // Limits of its own, like the main window's columns: see `columnLimits`.
            .frame(minWidth: 0, idealWidth: 530, maxWidth: .infinity, minHeight: 0, idealHeight: 420, maxHeight: .infinity, alignment: .topLeading)
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 720, minHeight: 420)
        .redacted(reason: model.appearance.hidePersonalInfo ? .privacy : [])
        .onChange(of: navigation.selectedTab, initial: true) { _, tab in onTab(tab) }
    }
}

extension View {
    func settingsPane() -> some View {
        formStyle(.grouped)
            .toggleStyle(MiniSwitch())
            .controlSize(.small)
            .scrollContentBackground(.hidden)
            .contentMargins(.top, 8, for: .scrollContent)
    }
}

/// The switch Apple's guidelines ask for in a grouped form.
private struct MiniSwitch: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        LabeledContent {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch).labelsHidden().controlSize(.mini)
        } label: {
            configuration.label
        }
    }
}

/// A control's name, and a line on what it does.
struct SettingLabel: View {
    let title: LocalizedStringKey
    let detail: LocalizedStringKey

    init(_ title: LocalizedStringKey, _ detail: LocalizedStringKey) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

// MARK: - General

struct GeneralSettingsPane: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    var body: some View {
        @Bindable var appearance = model.appearance
        Form {
            Section("Notifications") {
                Toggle(isOn: Binding(get: { appearance.notifications }, set: { appearance.notifications = $0; model.updateBadge() })) {
                    SettingLabel("Notify me about new messages", "For chats you aren’t looking at, with a count on the Dock icon.")
                }
                if let id = Bundle.main.bundleIdentifier, let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
                    LabeledContent("Sounds and banners") {
                        Button("Open System Settings…") { openURL(url) }
                    }
                }
            }
            MiniChatSection(mini: model.miniChat)
            SoftwareUpdateSection()
            if model.servers.contains(where: { $0.signIn == nil }) {
                Section("API Key Servers") {
                    Toggle(isOn: $appearance.backgroundReplies) {
                        SettingLabel("Keep replies going in the background",
                                     "Replies finish even if you quit Cohort, but pictures in them show as files.")
                    }
                }
            }
        }
        .settingsPane()
    }
}

private struct MiniChatSection: View {
    let mini: MiniChat

    var body: some View {
        Section {
            LabeledContent {
                HotKeyRecorder(key: mini.hotKey, set: mini.setHotKey, listening: mini.pause)
            } label: {
                SettingLabel("Keyboard shortcut", "Opens the mini chat over any app.")
            }
            LabeledContent("Try it") {
                Button("Open Mini Chat") { mini.open() }
            }
        } header: {
            Text("Mini Chat")
        } footer: {
            Text(mini.hotKeyFailed
                 ? "Another app may be using this shortcut. Record a different one."
                 : "Type a message and press Return to start a new chat. Esc closes it. It works while Cohort is running, also with its window closed.")
                .font(.subheadline)
                .foregroundStyle(mini.hotKeyFailed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Privacy

struct PrivacySettingsPane: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var appearance = model.appearance
        Form {
            Section {
                Toggle(isOn: $appearance.loadWebMedia) {
                    SettingLabel("Load images and videos from the web", "When off, each one waits for a click.")
                }
                Toggle(isOn: $appearance.showLinkIcons) {
                    SettingLabel("Show website icons next to links", "Downloaded from each linked website.")
                }
            } header: {
                Text("Web Content")
            } footer: {
                Text("A message your agent was tricked into writing could leak information through a web address. Leave these off and Cohort fetches nothing from the web until you click it.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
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
                    SettingLabel("Install updates automatically", "When you quit Cohort.")
                }
                .disabled(!updater.automaticallyChecksForUpdates)
                LabeledContent {
                    Button("Check Now") { updater.checkForUpdates() }
                        .disabled(!updater.canCheckForUpdates)
                } label: {
                    Text(updater.lastUpdateCheckDate.map { "Last checked \($0.formatted(.relative(presentation: .named)))" }
                         ?? (updater.canCheckForUpdates ? "Not checked yet" : "Development builds don’t update"))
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
                if appearance.bubbleColor == .bot {
                    Text("Each chat uses that bot’s colour, as set on your Hermes server.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }

            Section("Text") {
                LabeledContent("Size") {
                    HStack(spacing: 12) {
                        Slider(value: $appearance.textSize, in: AppearanceSettings.textSizes, step: 1)
                            .labelsHidden().frame(width: 200)
                        Text("\(Int(appearance.textSize)) pt")
                            .monospacedDigit().foregroundStyle(.secondary).frame(width: 44, alignment: .trailing)
                    }
                }
            }

            Section("Chat Background") {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 92, maximum: 120), spacing: 12)], spacing: 12) {
                    ForEach(ChatBackground.presets) { style in
                        BackgroundTile(title: style.title, selected: appearance.background == style) {
                            if style == .translucent {
                                TranslucentSample()
                            } else {
                                ChatBackdrop(style: style, image: nil, tint: previewTint, dim: 0)
                            }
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
                if appearance.hasWallpaper {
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
            if theme.background == .translucent { TranslucentSample() }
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
                        .background(theme.receivedBubble,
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
