import AppKit
import HermesKit
import SwiftUI

/// The little window a shortcut brings up over any app: type, press Return, and the message starts a new
/// chat in Cohort.
@Observable
public final class MiniChat {
    @ObservationIgnored let model: AppModel
    /// Kept when it's closed, in case that was an accident.
    var text = ""
    private(set) var hotKey: HotKey?
    /// macOS wouldn't give us the shortcut.
    private(set) var hotKeyFailed = false
    private var botID: UUID?
    @ObservationIgnored private var panel: MiniChatPanel?
    /// Goes up each time it opens, so the field takes the keyboard again.
    private(set) var openings = 0

    private static let keyDefault = "miniChatShortcut", botDefault = "miniChatBot"

    public init(model: AppModel) {
        self.model = model
        hotKey = model.defaults.data(forKey: Self.keyDefault).flatMap { try? JSONDecoder().decode(HotKey.self, from: $0) }
        botID = model.defaults.string(forKey: Self.botDefault).flatMap(UUID.init)
    }

    /// Start listening for the shortcut.
    public func start() {
        GlobalHotKey.shared.pressed = { [weak self] in self?.toggle() }
        hotKeyFailed = !GlobalHotKey.shared.register(hotKey)
    }

    // MARK: The shortcut

    func setHotKey(_ key: HotKey?) -> String? {
        guard GlobalHotKey.shared.register(key) else {
            GlobalHotKey.shared.register(hotKey)
            return String(localized: "macOS won’t allow \(key?.display ?? "that"). Try adding ⌘ or ⌃.")
        }
        hotKey = key
        hotKeyFailed = false
        model.defaults.set(key.flatMap { try? JSONEncoder().encode($0) }, forKey: Self.keyDefault)
        return nil
    }

    /// While a new one is being recorded the old one does nothing.
    func pause(_ paused: Bool) { GlobalHotKey.shared.register(paused ? nil : hotKey) }

    // MARK: Who it talks to

    var bots: [AgentState] { model.agents.filter { !$0.isLocked } }

    /// The one used here last; at first, the one open in Cohort.
    var bot: AgentState? {
        bots.first { $0.id == botID } ?? bots.first { $0.id == model.selection?.agentID }
            ?? bots.first { $0.account.pinned } ?? bots.first
    }

    func choose(_ agent: AgentState) {
        botID = agent.id
        model.defaults.set(agent.id.uuidString, forKey: Self.botDefault)
    }

    func chooseNext(_ by: Int = 1) {
        let all = bots
        guard all.count > 1, let i = all.firstIndex(where: { $0 === bot }) else { return }
        choose(all[(i + by + all.count) % all.count])
    }

    // MARK: Opening and closing

    public func toggle() { if panel?.isVisible == true { close() } else { open() } }

    public func open() {
        let panel = panel ?? MiniChatPanel(self)
        self.panel = panel
        openings += 1
        if let bot { Task { await model.loadCommands(bot) } }
        panel.present()
    }

    public func close() { panel?.dismiss() }

    /// Start the chat and show it in Cohort's main window.
    func send(_ text: String? = nil) {
        let text = (text ?? self.text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let bot else { return }
        self.text = ""
        close()
        model.startChat(in: bot, sending: text)
        showCohort()
    }

    func showCohort() {
        close()
        model.showMainWindow()
    }
}

/// Takes the keyboard without bringing Cohort's other windows forward.
final class MiniChatPanel: NSPanel, NSWindowDelegate {
    static let width: CGFloat = 660
    /// Room around the glass for its shadow.
    static let margin: CGFloat = 28
    private weak var mini: MiniChat?
    private var top: CGFloat = 0

    init(_ mini: MiniChat) {
        self.mini = mini
        super.init(contentRect: NSRect(x: 0, y: 0, width: Self.width + Self.margin * 2, height: 64 + Self.margin * 2),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false   // the glass has its own; a window's would outline the margin
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        isMovableByWindowBackground = true
        animationBehavior = .none
        title = String(localized: "Mini Chat")
        delegate = self
        let view = MiniChatView(mini: mini) { [weak self] in self?.fit($0) }
        let hosting = NSHostingView(rootView: view.environment(mini.model))
        hosting.sizingOptions = []
        contentView = hosting
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    /// Esc, wherever the keyboard is.
    override func cancelOperation(_ sender: Any?) { mini?.close() }

    /// Where Spotlight-like windows go: centred, a little above the middle, on the screen you're using.
    func present() {
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            top = area.maxY - area.height * 0.24 + Self.margin
            setFrame(NSRect(x: (area.midX - frame.width / 2).rounded(), y: (top - frame.height).rounded(), width: frame.width, height: frame.height), display: true)
        }
        let quiet = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        alphaValue = quiet ? 1 : 0
        makeKeyAndOrderFront(nil)
        orderFrontRegardless()
        if !quiet { NSAnimationContext.runAnimationGroup { $0.duration = 0.12; animator().alphaValue = 1 } }
    }

    func dismiss() {
        guard isVisible else { return }
        orderOut(nil)
    }

    /// Grow downwards from the same top edge.
    private func fit(_ height: CGFloat) {
        let height = height.rounded(.up)
        guard abs(height - frame.height) > 0.5 else { return }
        setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: frame.width, height: height), display: true)
    }

    /// Clicking anywhere else closes it.
    func windowDidResignKey(_ notification: Notification) { dismiss() }
}

struct MiniChatView: View {
    @Environment(AppModel.self) private var model
    @Bindable var mini: MiniChat
    var onHeight: (CGFloat) -> Void = { _ in }
    @FocusState private var focused: Bool
    @State private var menu = SlashMenu()

    var body: some View {
        VStack(spacing: 10) {
            bar
            if menu.isOpen {
                SlashMenuList(menu: menu, tint: mini.bot?.tint ?? .accentColor, maxHeight: 312, pick: pick)
                    .glassEffect(.regular, in: .rect(cornerRadius: 22))
            }
        }
        .frame(width: MiniChatPanel.width)
        .padding(MiniChatPanel.margin)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onHeight($0) }
        .frame(maxHeight: .infinity, alignment: .top)
        .redacted(reason: model.appearance.hidePersonalInfo ? .privacy : [])
        .onChange(of: mini.openings, initial: true) {
            focused = true
            updateMenu()
        }
        .onChange(of: mini.text) { updateMenu() }
        .onChange(of: mini.bot?.id) { updateMenu() }
        .onChange(of: mini.bot?.commands) { updateMenu() }
    }

    private var bar: some View {
        HStack(alignment: .center, spacing: 14) {
            botMenu
            if let bot = mini.bot {
                TextField("", text: $mini.text, prompt: Text("Ask \(model.shown(bot.displayName))").foregroundStyle(.secondary), axis: .vertical)
                    .textFieldStyle(.plain)
                    .font(.system(size: 22, weight: .regular))
                    .lineLimit(1...5)
                    .focused($focused)
                    .onSubmit(send)
                    .slashKeys(menu, pick: complete, escape: mini.close)
                    .onKeyPress(.tab, phases: .down) { press in
                        mini.chooseNext(press.modifiers.contains(.shift) ? -1 : 1)
                        return .handled
                    }
                    .accessibilityLabel("Message \(bot.displayName)")
                trailing(bot)
            } else {
                Text(model.agents.isEmpty ? "Connect Cohort to Hermes first" : "Sign in again in Cohort")
                    .font(.system(size: 22)).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Open Cohort", action: mini.showCohort).buttonStyle(.glass).controlSize(.large)
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 16)
        .padding(.vertical, 14)
        .frame(minHeight: 64)
        .glassEffect(.regular, in: .rect(cornerRadius: 32))
        .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
    }

    @ViewBuilder private var botMenu: some View {
        if let bot = mini.bot {
            AgentAvatar(agent: bot, size: 36, working: false)
                .help(mini.bots.count > 1 ? "\(model.shown(bot.displayName)). Tab switches bots." : model.shown(bot.displayName))
        } else {
            Image(systemName: "bubble.left.and.bubble.right.fill").font(.system(size: 20)).foregroundStyle(.secondary).frame(width: 36, height: 36)
        }
    }

    @ViewBuilder private func trailing(_ bot: AgentState) -> some View {
        // The placeholder says who it is until you type.
        if mini.bots.count > 1, !mini.text.isEmpty {
            Text(model.shown(bot.displayName))
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: 140, alignment: .trailing)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityHidden(true)
        }
        if bot.server == nil {
            Group {
                if case .connecting = bot.connection { ProgressView().controlSize(.small) } else {
                    Image(systemName: "wifi.slash").foregroundStyle(.secondary)
                }
            }
            .help("\(model.shown(bot.displayName)) can’t be reached right now. Your message will wait in Cohort for you to send.")
        }
        Menu {
            if mini.bots.count > 1 {
                Picker("Bot", selection: Binding(get: { mini.bot?.id }, set: { id in mini.bots.first { $0.id == id }.map(mini.choose) })) {
                    ForEach(mini.bots) { Text(model.shown($0.displayName)).tag(UUID?.some($0.id)) }
                }
                .pickerStyle(.inline)
            }
            Divider()
            Button("Open Cohort", action: mini.showCohort)
            Button("Change Shortcut…") {
                mini.close()
                SettingsWindowController.show(tab: .general, model: model)
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 18, weight: .semibold)).frame(width: 34, height: 34).contentShape(.circle)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .foregroundStyle(.secondary)
        .fixedSize()
        .help("Bots and Options")
        .accessibilityLabel("Bots and Options")
    }

    private func updateMenu() {
        guard let bot = mini.bot, mini.text.hasPrefix("/") else { return menu.update(mini.text, []) }
        menu.update(mini.text, SlashCommand.available(bot, in: nil))
        Task {
            await model.loadCommands(bot)
            if mini.text.hasPrefix("/model") { await model.loadModelOptions(bot) }
            menu.update(mini.text, SlashCommand.available(bot, in: nil))
        }
    }

    private func complete(_ s: SlashSuggestion) {
        mini.text = s.line + (s.option == nil && s.command.takesArgument ? " " : "")
    }

    private func pick(_ s: SlashSuggestion) {
        if s.isOpenEnded { complete(s) } else { mini.send(s.line) }
    }

    private func send() {
        if menu.isOpen, let s = menu.current { pick(s) } else { mini.send() }
    }
}
