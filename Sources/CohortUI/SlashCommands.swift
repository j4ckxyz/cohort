import AppKit
import HermesKit
import SwiftUI

// MARK: - What can be run

extension SlashCommand {
    fileprivate static func app(_ name: String, _ detail: String, hint: String? = nil, options: [String] = [], aliases: [String] = []) -> SlashCommand {
        SlashCommand(name: name, detail: detail, hint: hint, options: options, kind: .app, aliases: aliases)
    }

    /// Cohort's own commands, for what Hermes' version of them would do to a terminal or behind Cohort's back.
    static func ofCohort(_ agent: AgentState, in chat: ConversationState?) -> [SlashCommand] {
        let gateway = agent.server?.gateway != nil
        let started = chat?.sessionID != nil
        var out: [SlashCommand] = []
        if started { out.append(.app("new", "Start a new chat", hint: "[message]", aliases: ["reset", "clear"])) }
        if chat?.isBusy == true { out.append(.app("stop", "Stop the reply")) }
        if started, chat?.canRetry == true || gateway { out.append(.app("retry", "Send your last message again, in place of the reply to it")) }
        if started, gateway {
            out.append(.app("undo", "Take back your last message and the reply to it"))
            out.append(.app("compress", "Summarise the older part of this chat to make room", hint: "[what to keep]", aliases: ["compact"]))
        }
        if started { out.append(.app("title", "Rename this chat", hint: "<name>")) }
        if agent.server?.canPickModel == true {
            out.append(.app("model", "Choose the model for this chat", hint: "<model>",
                            options: agent.modelOptions.map { $0.providers.flatMap(\.models) } ?? []))
        }
        if chat != nil { out.append(.app("help", "List the commands you can use here")) }
        return out
    }

    /// Everything that can be run here.
    static func available(_ agent: AgentState, in chat: ConversationState?) -> [SlashCommand] {
        let own = ofCohort(agent, in: chat)
        // Where Cohort has a command of its own, that's the one, even while it doesn't apply.
        let taken: Set<String> = ["new", "stop", "retry", "undo", "compress", "title", "model", "help"]
        return own + (agent.commands ?? []).filter { !taken.contains($0.name) }
    }

    func answers(to name: String) -> Bool { self.name.lowercased() == name || aliases.contains { $0.lowercased() == name } }
}

/// One row of the menu: a command, or a word that can follow one.
struct SlashSuggestion: Identifiable, Equatable {
    var command: SlashCommand
    var option: String?
    /// What was typed already says it all.
    var exact: Bool

    var id: String { command.name + " " + (option ?? "") }
    var title: String { option ?? "/" + command.name }
    /// The whole line once it's picked.
    var line: String { "/" + command.name + (option.map { " " + $0 } ?? "") }
    /// Picking it leaves something to type.
    var isOpenEnded: Bool { option == nil && (command.needsArgument || command.kind == .skill && !exact) }

    static func matching(_ text: String, in commands: [SlashCommand]) -> [SlashSuggestion] {
        guard text.first == "/", !text.contains("\n") else { return [] }
        let typed = text.dropFirst()
        if let space = typed.firstIndex(of: " ") {
            let name = typed[..<space].lowercased(), rest = typed[typed.index(after: space)...].lowercased()
            guard let command = commands.first(where: { $0.answers(to: name) }), !command.options.isEmpty else { return [] }
            let options = command.options.filter { rest.isEmpty || (command.kind == .app ? $0.lowercased().contains(rest) : $0.lowercased().hasPrefix(rest)) }
            if options.count == 1, options[0].lowercased() == rest { return [] }
            return options.map { SlashSuggestion(command: command, option: $0, exact: false) }
        }
        let query = typed.lowercased()
        guard !query.contains("/"), !query.contains(where: \.isWhitespace) else { return [] }
        func rank(_ c: SlashCommand) -> Int? {
            let names = [c.name.lowercased()] + c.aliases.map { $0.lowercased() }
            // Skills that came with Hermes and were never used only show up when looked for.
            if query.isEmpty { return c.kind == .skill && c.bundled && c.usage == 0 ? nil : 0 }
            if names.contains(query) { return 0 }
            if names.contains(where: { $0.hasPrefix(query) }) { return 1 }
            if names.contains(where: { $0.contains(query) }) { return 2 }
            if query.count > 2, c.detail.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber }).contains(where: { $0.hasPrefix(query) }) { return 3 }
            return nil
        }
        func order(_ c: SlashCommand) -> Int { switch c.kind { case .app: 0; case .command: 1; case .skill: 2 } }
        return commands.enumerated().compactMap { i, c in rank(c).map { (i, c, $0) } }
            .sorted { a, b in
                if a.2 != b.2 { return a.2 < b.2 }
                if order(a.1) != order(b.1) { return order(a.1) < order(b.1) }
                if a.1.usage != b.1.usage { return a.1.usage > b.1.usage }
                return a.0 < b.0
            }
            .map { SlashSuggestion(command: $0.1, exact: $0.1.answers(to: query)) }
    }
}

/// The list that opens over a message field when you type a slash, and where you are in it.
@Observable
final class SlashMenu {
    private(set) var suggestions: [SlashSuggestion] = []
    private(set) var selected: SlashSuggestion.ID?
    /// Closed with Esc while the field said this.
    @ObservationIgnored private var dismissed: String?
    @ObservationIgnored private var text = ""

    var isOpen: Bool { !suggestions.isEmpty }
    var current: SlashSuggestion? { suggestions.first { $0.id == selected } }

    func update(_ text: String, _ commands: [SlashCommand]) {
        let changed = text != self.text
        self.text = text
        if dismissed != nil, dismissed != text { dismissed = nil }
        // Two providers can offer a model of one name, and a list can't hold two rows alike.
        var seen = Set<String>()
        let found = (dismissed == nil ? SlashSuggestion.matching(text, in: commands) : []).filter { seen.insert($0.id).inserted }
        if found != suggestions { suggestions = found }
        // Typing goes back to the best match. An argument starts with none: Return sends what you typed.
        if changed || current == nil { selected = text.contains(" ") ? nil : suggestions.first?.id }
    }

    func move(_ by: Int) {
        guard !suggestions.isEmpty else { return }
        guard let i = suggestions.firstIndex(where: { $0.id == selected }) else {
            selected = (by > 0 ? suggestions.first : suggestions.last)?.id
            return
        }
        selected = suggestions[(i + by + suggestions.count) % suggestions.count].id
    }

    func select(_ id: SlashSuggestion.ID) { selected = id }

    func close() {
        dismissed = text
        suggestions = []
        selected = nil
    }
}

// MARK: - Running them

extension ConversationState {
    public var slashCommands: [SlashCommand] { SlashCommand.available(agent, in: self) }

    /// What's in the composer is a command rather than a message. (With an API key, only Cohort's own are.)
    var typedCommand: SlashLine? {
        guard agent.server != nil, let line = SlashLine(draftText) else { return nil }
        if slashCommands.contains(where: { $0.answers(to: line.name) }) { return line }
        return agent.server?.gateway != nil ? line : nil
    }

    /// Run the composer's text if it's a command. False if it's a message.
    func runTypedCommand() -> Bool {
        guard let line = typedCommand else { return false }
        draftText = ""
        Task { await run(line) }
        return true
    }

    /// Send a line that turned out not to be a command as the message it was.
    public func sendAsMessage(_ note: ChatItem) {
        guard let line = note.command?.line, !isBusy else { return }
        removeNote(note.id)
        send(line)
    }

    private func run(_ line: SlashLine) async {
        if let own = SlashCommand.ofCohort(agent, in: self).first(where: { $0.answers(to: line.name) }) {
            return await runOwn(own.name, line)
        }
        await app?.loadCommands(agent)
        guard agent.commands != nil else {
            giveBack(line.text)
            return showAttachmentError("Couldn’t get \(agent.displayName)’s commands. Try again in a moment.")
        }
        guard let command = slashCommands.first(where: { $0.answers(to: line.name) }) else {
            _ = addNote(line.text, unknown(line), failed: true, sendable: !isBusy)
            return
        }
        await runOnServer(command, line)
    }

    private func unknown(_ line: SlashLine) -> String {
        if ["stop", "retry", "undo", "compress", "title", "new"].contains(line.name) { return "/\(line.name) has nothing to work on yet." }
        return SlashCommand.isForOtherApps(line.name) ? "/\(line.name) is for Hermes’ own terminal app."
            : "\(agent.displayName) has no /\(line.name) command."
    }

    private func runOnServer(_ command: SlashCommand, _ line: SlashLine) async {
        guard let server = agent.server else { return giveBack(line.text) }
        if isBusy, command.kind == .skill {
            giveBack(line.text)
            return showAttachmentError("\(agent.displayName) is still replying. Run this when the reply is done.")
        }
        let note = addNote(line.text, running: true)
        do {
            let session = try await ensureSession(server)
            // Under its real name: what you typed may be an alias.
            var real = line
            real.name = command.name
            switch try await agent.client.runSlash(real, skill: command.kind == .skill, sessionID: session) {
            case .output(let text):
                finishNote(note, text.isEmpty ? "Done." : text)
                // Some change the chat itself, or start work in it.
                await sync()
            case .message(let text, let display, let notice):
                if isBusy {
                    removeNote(note)
                    giveBack(line.text)
                    return showAttachmentError("\(agent.displayName) is still replying. Run this when the reply is done.")
                }
                if let notice, !notice.isEmpty { finishNote(note, notice) } else { removeNote(note) }
                let attachments = draftAttachments
                draftAttachments = []
                send(text, display: display ?? line.text, attachments: attachments)
            case .prefill(let text, let notice):
                if let notice, !notice.isEmpty { finishNote(note, notice) } else { removeNote(note) }
                giveBack(text)
            }
        } catch {
            finishNote(note, Self.explain(error), failed: true)
        }
    }

    private static func explain(_ error: Error) -> String {
        guard let e = error as? HermesError else { return error.localizedDescription }
        if case .server(let status, let message, _) = e, status < 500, !message.isEmpty { return message }
        return e.fullMessage
    }

    private func runOwn(_ name: String, _ line: SlashLine) async {
        switch name {
        case "new":
            if line.argument.isEmpty { app?.startNewChat(in: agent) } else { app?.startChat(in: agent, sending: line.argument) }
        case "stop": stop()
        case "retry": if canRetry { retry() } else { await retryLast(line) }
        case "undo": await undoLast(line)
        case "compress":
            guard let session = sessionID, idle(line) else { return }
            let note = addNote(line.text, running: true)
            do {
                let result = try await agent.client.compress(sessionID: session, focus: line.argument)
                await reread()
                finishNote(note, result)
            } catch { finishNote(note, Self.explain(error), failed: true) }
        case "title":
            guard let session, !line.argument.isEmpty else {
                _ = addNote(line.text, line.argument.isEmpty ? "Type the new name after /title." : "This chat can’t be renamed yet.", failed: true)
                return
            }
            await app?.renameSession(agent, session, to: line.argument)
        case "model": await chooseModel(line)
        default:
            await app?.loadCommands(agent)
            let all = slashCommands
            func list(_ title: String, _ kind: SlashCommand.Kind) -> String? {
                let rows = all.filter { $0.kind == kind && !(kind == .skill && $0.bundled && $0.usage == 0) }
                return rows.isEmpty ? nil : "**\(title)**\n" + rows.map { "- `/\($0.name)\($0.hint.map { " " + $0 } ?? "")` \($0.detail)" }.joined(separator: "\n")
            }
            _ = addNote(line.text, [list("Cohort", .app), list(agent.displayName, .command), list("Skills", .skill)].compactMap { $0 }.joined(separator: "\n\n"))
        }
    }

    private func idle(_ line: SlashLine) -> Bool {
        if !isBusy { return true }
        giveBack(line.text)
        showAttachmentError("\(agent.displayName) is still replying. Stop the reply first, or wait for it.")
        return false
    }

    /// Your newest message in the transcript.
    private func lastMessage() async -> HermesMessage? {
        await loadIfNeeded()
        await sync()
        let newest = shownMessages.last { $0.role == "user" && $0.isConversational && $0.display_kind != "steer" && $0.display_kind != "hidden" && $0.timelineEvent == nil }
        // Of two copies, the newer row is the one Hermes still works from.
        return newest.flatMap { m in serverMessages.filter { Self.isCopy($0, of: m) }.max { (Int($0.id) ?? 0) < (Int($1.id) ?? 0) } } ?? newest
    }

    private func undoLast(_ line: SlashLine) async {
        guard sessionID != nil, idle(line) else { return }
        guard let row = await lastMessage() else {
            _ = addNote(line.text, "There’s no message to take back.", failed: true)
            return
        }
        do {
            try await takeBack(row)
            if draftText.isEmpty { draftText = MessageContent.extract(MessageWrapper.parse(row.text).body).text }
        } catch { _ = addNote(line.text, Self.explain(error), failed: true) }
    }

    private func retryLast(_ line: SlashLine) async {
        guard sessionID != nil, idle(line) else { return }
        guard let row = await lastMessage() else {
            _ = addNote(line.text, "There’s no message to send again.", failed: true)
            return
        }
        let body = MessageWrapper.parse(row.text).body
        let shown = MessageContent.extract(body)
        guard row.imageCount == 0, !shown.media.contains(where: { if case .image = $0 { true } else { false } }) else {
            _ = addNote(line.text, "Your last message had pictures, which have to be attached again.", failed: true)
            return
        }
        do {
            try await takeBack(row)
            // A skill's message goes again whole; otherwise without the framing the server added.
            send(SlashCommand.isSkillMessage(row.text) ? row.text : body, display: app?.sentAs(shown.text) ?? body, attachments: [])
        } catch { _ = addNote(line.text, Self.explain(error), failed: true) }
    }

    private func chooseModel(_ line: SlashLine) async {
        await app?.loadModelOptions(agent)
        let all = (agent.modelOptions?.providers ?? []).flatMap { p in p.models.map { (provider: p.slug, model: $0) } }
        let wanted = line.argument.lowercased()
        let current = model?.model ?? agent.modelOptions?.model
        guard !wanted.isEmpty else {
            _ = addNote(line.text, (current.map { "This chat uses \($0). " } ?? "") + "Type /model and a name to change it.")
            return
        }
        let exact = all.filter { $0.model.lowercased() == wanted }
        let close = exact.isEmpty ? all.filter { $0.model.lowercased().contains(wanted) } : exact
        // Several providers may have it; the one in use goes first.
        let here = close.first { $0.provider == (model?.provider ?? agent.modelOptions?.provider) } ?? close.first
        guard let pick = here, Set(close.map(\.model)).count == 1 else {
            _ = addNote(line.text, close.isEmpty ? "\(agent.displayName) has no model called “\(line.argument)”."
                        : "Which one? " + close.prefix(8).map(\.model).joined(separator: ", "), failed: true)
            return
        }
        setModel(ModelChoice(provider: pick.provider, model: pick.model, effort: model?.effort))
        _ = addNote(line.text, "This chat uses \(pick.model) from your next message.")
    }
}

// MARK: - The menu

/// The commands that match what's being typed.
struct SlashMenuList: View {
    @Environment(AppModel.self) private var model
    let menu: SlashMenu
    let tint: Color
    var maxHeight: CGFloat = 264
    let pick: (SlashSuggestion) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(menu.suggestions) { row($0) }
                }
                .padding(6)
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: min(maxHeight, CGFloat(menu.suggestions.count) * Self.rowHeight + 12))
            .onChange(of: menu.selected) { if let id = menu.selected { proxy.scrollTo(id) } }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Commands")
    }

    private static let rowHeight: CGFloat = 30

    private func row(_ s: SlashSuggestion) -> some View {
        let on = s.id == menu.selected
        return Button { pick(s) } label: {
            HStack(spacing: 8) {
                Image(systemName: s.command.kind == .skill ? "book.closed" : s.command.kind == .app ? "macwindow" : "terminal")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 16)
                    .opacity(0.7)
                HStack(spacing: 5) {
                    Text(s.title).fontWeight(.medium)
                    if s.option == nil, let hint = s.command.hint {
                        Text(hint.count > 30 ? String(hint.prefix(29)) + "…" : hint).opacity(0.55)
                    }
                }
                .lineLimit(1)
                .layoutPriority(1)
                Spacer(minLength: 12)
                if s.option == nil {
                    Text(model.shown(s.command.detail)).font(.callout).opacity(0.65).lineLimit(1).truncationMode(.tail)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: Self.rowHeight)
            .frame(maxWidth: .infinity)
            .foregroundStyle(on ? AnyShapeStyle(.white) : AnyShapeStyle(.primary))
            .background(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.clear), in: .rect(cornerRadius: 8))
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .id(s.id)
        .help(s.command.detail)
        .accessibilityLabel("\(s.title), \(s.command.detail)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

extension View {
    /// Arrows, Tab and Esc for the menu while the message field has the keyboard. `escape` is for when it's closed.
    func slashKeys(_ menu: SlashMenu, pick: @escaping (SlashSuggestion) -> Void, escape: (() -> Void)? = nil) -> some View {
        onKeyPress(keys: [.upArrow, .downArrow, .tab, .escape], phases: [.down, .repeat]) { press in
            guard menu.isOpen else {
                guard press.key == .escape, let escape else { return .ignored }
                escape()
                return .handled
            }
            switch press.key {
            case .upArrow: menu.move(-1)
            case .downArrow: menu.move(1)
            case .tab: if let s = menu.current ?? menu.suggestions.first { pick(s) }
            default: menu.close()
            }
            return .handled
        }
    }
}

/// What came of a command, shown to you only.
struct CommandResultView: View {
    @Environment(AppModel.self) private var model
    let item: ChatItem
    let result: ChatItem.CommandResult
    var conversation: ConversationState?
    @State private var expanded = false

    /// Terminal output lines up in columns.
    private var isLaidOut: Bool {
        item.text.contains { ("\u{2500}"..."\u{259F}").contains($0) } || item.text.contains("   ") && !item.text.contains("**")
    }
    private var lines: Int { item.text.split(separator: "\n", omittingEmptySubsequences: false).count }
    private var isLong: Bool { lines > 16 || item.text.count > 1_800 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                if result.running {
                    ProgressView().controlSize(.mini).frame(width: 14)
                } else {
                    Image(systemName: result.failed ? "exclamationmark.triangle.fill" : "terminal")
                        .foregroundStyle(result.failed ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        .frame(width: 14)
                }
                Text(model.shown(result.line)).fontWeight(.medium).lineLimit(1)
                Spacer(minLength: 8)
                if !result.running, let conversation {
                    Button { conversation.removeNote(item.id) } label: { Image(systemName: "xmark").font(.caption2.weight(.bold)) }
                        .buttonStyle(.plain)
                        .foregroundStyle(.tertiary)
                        .help("Dismiss. Only you see this, and only until you quit.")
                        .accessibilityLabel("Dismiss")
                }
            }
            .font(.callout)
            if !item.text.isEmpty {
                Group {
                    if isLaidOut {
                        ScrollView(.horizontal) {
                            Text(model.shown(item.text)).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).fixedSize()
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    } else {
                        RichText(text: item.text).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .frame(maxHeight: isLong && !expanded ? 250 : nil, alignment: .top)
                .clipped()
            }
            if isLong || result.sendable {
                HStack(spacing: 12) {
                    if isLong { Button(expanded ? "Show Less" : "Show All") { expanded.toggle() } }
                    if result.sendable, let conversation {
                        Button("Send as Message") { conversation.sendAsMessage(item) }.disabled(conversation.isBusy)
                    }
                }
                .buttonStyle(.link)
                .font(.callout)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(model.appearance.hasWallpaper ? AnyShapeStyle(Color.receivedBubbleOnWallpaper) : AnyShapeStyle(.fill.quaternary),
                    in: .rect(cornerRadius: 12))
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
    }
}
