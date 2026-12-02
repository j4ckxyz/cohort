import HermesKit
import SwiftUI

struct DetailView: View {
    @Environment(AppModel.self) private var model
    let item: SidebarItem?

    var body: some View {
        if let item, let agent = model.agent(item.agentID) {
            if agent.needsKey {
                NeedsKeyView(agent: agent)
            } else if agent.needsSignIn {
                SignInAgainView(agent: agent)
            } else if let error = agent.connection.error, agent.server == nil {
                AgentErrorView(agent: agent, error: error)
            } else if agent.server == nil {
                ProgressView("Connecting to \(agent.displayName)…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if case .routines(_, let jobID) = item {
                RoutinesView(agent: agent, jobID: jobID)
            } else if let conversation = model.conversation(for: item) {
                ConversationView(conversation: conversation)
                    .id(ObjectIdentifier(conversation))
            }
        } else {
            ContentUnavailableView("No Agent Selected", systemImage: "bubble.left.and.bubble.right",
                                   description: Text("Choose an agent in the sidebar to start chatting."))
        }
    }
}

/// A profile found on the server that has no key we can use yet.
struct NeedsKeyView: View {
    @Environment(AppModel.self) private var model
    let agent: AgentState
    @State private var key = ""
    @State private var busy = false
    @State private var attempted = false
    @State private var copied = false

    private var profile: String { agent.account.endpoint.profile ?? "default" }

    var body: some View {
        VStack(spacing: 14) {
            AgentAvatar(agent: agent, size: 72, working: model.isWorking(agent))
            Text("\(agent.displayName) Needs Its Own API Key").font(.title2.weight(.semibold))
            Text("Every Hermes profile checks its own API_SERVER_KEY in ~/.hermes/profiles/\(profile)/.env, and new profiles start without one. Once a key is set it works straight away, no restart needed.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
            HStack {
                SecureField("API key for \(profile)", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 300)
                    .onSubmit(connect)
                Button(action: connect) {
                    if busy { ProgressView().controlSize(.small) } else { Text("Connect") }
                }
                .buttonStyle(.borderedProminent)
                .disabled(key.isEmpty || busy)
            }
            if attempted && !busy, let error = agent.connection.error {
                Text(agent.needsKey ? "That key was rejected by \(profile)." : model.shown(error.fullMessage))
                    .font(.callout).foregroundStyle(.orange)
            }
            Divider().frame(width: 320).padding(.vertical, 4)
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(ProfileDiscovery.keyPrompt(profile: profile, host: agent.account.endpoint.displayHost),
                                               forType: .string)
                copied = true
            } label: {
                Label(copied ? "Copied" : "Copy Prompt for Your Agent", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            Text("Paste it to your Hermes agent and it will create the key. Profiles holding the same key string accept the same key, so Cohort tries the key you already added first.")
                .font(.caption)
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
        }
        .padding(40)
        .scrollsWhenShort()
        .navigationTitle(agent.displayName)
        .navigationSubtitle("Locked")
    }

    private func connect() {
        guard !key.isEmpty, !busy else { return }
        busy = true
        attempted = true
        Task {
            await model.updateKey(agent, key: key)
            busy = false
            if agent.connection.error == nil { key = "" }
        }
    }
}

struct AgentErrorView: View {
    @Environment(AppModel.self) private var model
    let agent: AgentState
    let error: HermesError

    var body: some View {
        ContentUnavailableView {
            Label(error.errorDescription ?? "Can’t Connect", systemImage: "exclamationmark.triangle")
        } description: {
            VStack(spacing: 6) {
                Text(error.recoverySuggestion ?? "")
                Text(agent.account.endpoint.displayHost + (agent.account.endpoint.profile.map { " · profile \($0)" } ?? ""))
                    .privacySensitive()
                    .font(.caption).foregroundStyle(.tertiary).textSelection(.enabled)
            }
        } actions: {
            HStack {
                Button("Try Again") { Task { await model.connect(agent) } }
                    .keyboardShortcut("r")
                    .buttonStyle(.borderedProminent)
                Button("Setup Help") { model.presentingHelp = true }
            }
        }
        .scrollsWhenShort()
    }
}

struct ConversationView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowState.self) private var window: WindowState?
    @Bindable var conversation: ConversationState
    @FocusState private var composerFocused: Bool
    @State private var dropTargeted = false
    /// Following the newest message. Off as soon as you scroll up to read back.
    @State private var atBottom = true
    /// You're scrolling right now.
    @State private var scrolling = false
    /// The height messages are shown in, between the toolbar and the composer.
    @State private var viewport: CGFloat = 0
    private var following: Bool { atBottom && !scrolling }

    var body: some View {
        let agent = conversation.agent
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let note = agent.server?.limitationNote {
                        Banner(text: note, systemImage: "info.circle", tint: .secondary)
                    }
                    if conversation.hasEarlier {
                        Button {
                            Task { await conversation.loadEarlier() }
                        } label: {
                            if conversation.loadingEarlier { ProgressView().controlSize(.small) } else { Text("Load Earlier Messages") }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                    }
                    if conversation.items.isEmpty && conversation.phase != .loading {
                        EmptyConversation(agent: agent, anyFile: conversation.takesAnyFile)
                    }
                    ForEach(Array(conversation.items.enumerated()), id: \.element.id) { index, item in
                        if let header = dateHeader(at: index) {
                            Text(header).font(.caption).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity).padding(.vertical, 6)
                        }
                        MessageRow(item: item, agent: agent, conversation: conversation)
                            .transition(.asymmetric(
                                insertion: .scale(scale: 0.9, anchor: item.role == .user ? .bottomTrailing : .bottomLeading)
                                    .combined(with: .opacity).combined(with: .offset(y: 14)),
                                removal: .opacity))
                    }
                    if conversation.activity == nil, !conversation.isBusy, let id = conversation.sessionID,
                       model.isWorking(agent, session: id) {
                        Label("\(agent.displayName) is working on this…", systemImage: "ellipsis")
                            .symbolEffect(.variableColor.iterative, options: .repeating)
                            .font(.callout).foregroundStyle(.secondary)
                            .padding(.leading, 4)
                            .transition(.opacity)
                    }
                    if let activity = conversation.activity {
                        Label(activity, systemImage: "ellipsis")
                            .symbolEffect(.variableColor.iterative, options: .repeating)
                            .font(.callout).foregroundStyle(.secondary)
                            .padding(.leading, 4)
                            .transition(.opacity)
                    }
                    if case .failed(let e) = conversation.phase, e != .readOnlyChat {
                        Banner(text: model.shown(e.fullMessage), systemImage: "exclamationmark.triangle.fill", tint: .orange) {
                            if e == .runUnknown {
                                Button("Continue Chat") { Task { await conversation.continueAfterUnknownRun() } }
                            } else if conversation.canRetry {
                                Button("Retry") { conversation.retry() }
                                    .help("Send your last message again")
                            } else {
                                Button("Reload") { Task { await conversation.reload() } }
                            }
                        }
                    }
                    if let error = conversation.promptError {
                        Banner(text: model.shown(error), systemImage: "exclamationmark.triangle.fill", tint: .orange) {
                            Button("OK") { conversation.promptError = nil }
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 20)
                .padding(.top, 12)
                .frame(maxWidth: 820)
                // Never shorter than the space it's shown in. Otherwise the scroll view fills the gap with
                // a top inset to push a short chat down, and macOS draws the toolbar's backdrop over all of it.
                .frame(maxWidth: .infinity, minHeight: viewport, alignment: conversation.items.isEmpty ? .center : .bottom)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewport = $0 }
            .overlay {
                if conversation.phase == .loading { ProgressView() }
            }
            .defaultScrollAnchor(.bottom)
            // Images and videos load after layout; stay pinned to the newest message as they grow.
            .defaultScrollAnchor(following ? .bottom : nil, for: .sizeChanges)
            // Only your own scrolling decides whether to follow. Reacting to the geometry instead feeds
            // back into layout (following moves the content, which changes the geometry) and can loop.
            .onScrollPhaseChange { old, new, context in
                let byHand: [ScrollPhase] = [.tracking, .interacting, .decelerating]
                scrolling = byHand.contains(new)
                if !scrolling, byHand.contains(old) {
                    let g = context.geometry
                    atBottom = g.contentSize.height + g.contentInsets.bottom - g.visibleRect.maxY < 40
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !atBottom {
                    Button {
                        atBottom = true
                        withAnimation(.smooth) { proxy.scrollTo("bottom", anchor: .bottom) }
                    } label: {
                        Image(systemName: "chevron.down").font(.body.weight(.semibold)).frame(width: 18, height: 18)
                    }
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .padding(16)
                    .help("Jump to Latest")
                    .accessibilityLabel("Jump to Latest")
                    .transition(.scale(0.8).combined(with: .opacity))
                }
            }
            .animation(.snappy(duration: 0.2), value: atBottom)
            .task(id: conversation.items.first?.id) {
                guard CohortDebug.scrollToTop, let first = conversation.items.first?.id else { return }
                try? await Task.sleep(for: .seconds(2.5))
                proxy.scrollTo(first, anchor: .top)
            }
            .onChange(of: conversation.items.last?.id) {
                // Your own message always comes into view; anything else only if you're at the end.
                if conversation.items.last?.role == .user, conversation.items.last?.isLocal == true { atBottom = true }
                guard following else { return }
                withAnimation(.smooth) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: conversation.items.last?.text) { if following { proxy.scrollTo("bottom", anchor: .bottom) } }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                ForEach(conversation.prompts) { prompt in
                    PromptCard(conversation: conversation, prompt: prompt)
                        .padding(.horizontal, 20)
                        .padding(.top, 6)
                        .frame(maxWidth: 820)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
                if conversation.isReadOnly {
                    ReadOnlyBar(conversation: conversation)
                } else {
                    Composer(conversation: conversation, focused: $composerFocused)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .onDrop(of: [.fileURL, .image, .pdf, .audiovisualContent, .archive], isTargeted: $dropTargeted) { providers in
            guard agent.server != nil, !conversation.isReadOnly else { return false }
            conversation.attach(providers)
            composerFocused = true
            return true
        }
        .overlay {
            if dropTargeted && agent.server != nil && !conversation.isReadOnly {
                DropHighlight(tint: model.appearance.userBubble(bot: agent.tint), anyFile: conversation.takesAnyFile)
            }
        }
        .animation(.smooth(duration: 0.15), value: dropTargeted)
        .background {
            // Vertical only: the sidebar and inspector float over the window on macOS 26, and a
            // wallpaper running under them tints their glass.
            ChatBackdrop(style: model.appearance.background, image: model.appearance.customImage,
                         tint: agent.tint, dim: model.appearance.backgroundDim)
                .ignoresSafeArea(.container, edges: .vertical)
        }
        .navigationTitle(agent.displayName)
        .navigationSubtitle(model.shown(conversation.title))
        .task(id: agent.connection == .connected) { await conversation.opened() }
        .onAppear {
            composerFocused = true
            window?.chat = conversation
            if window?.isMain == false { model.windowOpened(conversation) }
        }
        .onDisappear {
            if window?.chat === conversation { window?.chat = nil }
            if window?.isMain == false { model.windowClosed(conversation) }
        }
    }

    private func dateHeader(at index: Int) -> String? {
        // Rows are made as they scroll into view, which can be after the chat got shorter.
        guard conversation.items.indices.contains(index), let date = conversation.items[index].date else { return nil }
        if index > 0, let prev = conversation.items[index - 1].date, date.timeIntervalSince(prev) < 3600 { return nil }
        let cal = Calendar.current
        if cal.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        return date.formatted(.dateTime.weekday(.wide).month().day().hour().minute())
    }
}

private struct EmptyConversation: View {
    let agent: AgentState
    let anyFile: Bool

    var body: some View {
        VStack(spacing: 10) {
            AgentAvatar(agent: agent, size: 64)
            Text(agent.displayName).font(.title2.weight(.semibold))
            Text("Send a message to start a new chat.").foregroundStyle(.secondary)
            Text(anyFile ? "Drop in any files, or paste a screenshot, to share them."
                         : "Drop in pictures, PDFs and documents, or paste a screenshot, to share them.")
                .font(.callout).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }
}

/// A timeline marker between messages: "Model changed", "Background process finished"…
private struct EventLine: View {
    @Environment(AppModel.self) private var model
    let event: TimelineEvent
    let date: Date?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: event.isWarning ? "exclamationmark.triangle.fill" : "sparkle")
                .foregroundStyle(event.isWarning ? AnyShapeStyle(.orange) : AnyShapeStyle(.tertiary))
            Text(model.shown(event.text))
                .lineLimit(2)
        }
        .font(.caption)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .frame(maxWidth: .infinity)
        .help(date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "")
        .accessibilityElement(children: .combine)
    }
}

struct MessageRow: View {
    @Environment(AppModel.self) private var model
    let item: ChatItem
    let agent: AgentState
    /// Where a message that didn't get through can be sent again (nil in routine transcripts).
    var conversation: ConversationState?

    var body: some View {
        if let event = item.event {
            EventLine(event: event, date: item.date)
        } else if let result = item.command {
            CommandResultView(item: item, result: result, conversation: conversation)
        } else {
            message
        }
    }

    private var message: some View {
        HStack(alignment: .bottom) {
            if item.role == .user { Spacer(minLength: 80) }
            VStack(alignment: item.role == .user ? .trailing : .leading, spacing: 6) {
                if let routine = item.routine {
                    Label(routine, systemImage: "clock.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(agent.tint)
                        .padding(.leading, 4)
                        .help("Sent by the routine “\(routine)”")
                }
                if !item.tools.isEmpty { ToolActivityView(tools: item.tools) }
                if !item.text.isEmpty || item.quote != nil
                    || (item.isStreaming && item.media.isEmpty && !item.tools.contains(where: \.running)) {
                    bubble
                }
                if !item.media.isEmpty {
                    MediaStack(media: item.media, agent: agent, alignment: isUser ? .trailing : .leading)
                }
                if item.imageCount > 0 {
                    Label("\(item.imageCount) image\(item.imageCount == 1 ? "" : "s")", systemImage: "photo")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let failure = item.failure, let conversation { undelivered(failure, conversation) }
            }
            if item.role == .assistant { Spacer(minLength: 80) }
        }
    }

    private var isUser: Bool { item.role == .user }

    private func undelivered(_ failure: HermesError, _ conversation: ConversationState) -> some View {
        HStack(spacing: 8) {
            Label("Not delivered", systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                .help(model.shown(failure.fullMessage))
            if !conversation.isReadOnly {
                Button("Retry") { conversation.retry(item.id) }.disabled(conversation.isBusy)
            }
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.text, forType: .string)
            }
            Button("Delete") { conversation.discard(item.id) }
        }
        .buttonStyle(.link)
        .font(.caption)
    }

    private var bubble: some View {
        let theme = model.appearance
        let fill = theme.userBubble(bot: agent.tint)
        let onFill: Color = theme.bubbleColor.prefersDarkText ? .black : .white
        return VStack(alignment: .leading, spacing: 6) {
            if let quote = item.quote { QuoteView(quote: quote, onFill: isUser) }
            if item.text.isEmpty {
                TypingIndicator()
            } else {
                RichText(text: item.text).font(.system(size: theme.textSize))
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .foregroundStyle(isUser ? AnyShapeStyle(onFill) : AnyShapeStyle(.primary))
        .tint(isUser ? onFill : .accentColor)
        .background {
            let shape = RoundedRectangle(cornerRadius: 18, style: .continuous)
            if isUser {
                shape.fill(fill.gradient)
            } else {
                shape.fill(theme.receivedBubble)
            }
        }
        .overlay {
            if item.routine != nil {
                RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(agent.tint.opacity(0.45), lineWidth: 1)
            }
        }
        .accessibilityLabel("\(isUser ? "You" : agent.displayName): \(model.shown(item.text))")
    }

    /// SwiftUI `Text` only renders inline Markdown, so turn block syntax (bullets, numbered
    /// lists, headings, fences) into readable plain-text equivalents first, then link bare URLs.
    static func render(_ text: String) -> AttributedString {
        var inFence = false
        let lines = text.components(separatedBy: "\n").map { line -> String in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") { inFence.toggle(); return "" }
            if inFence { return "`" + line.replacingOccurrences(of: "`", with: "ˋ") + "`" }
            let indent = String(repeating: "    ", count: (line.prefix { $0 == " " }.count) / 2)
            if trimmed.hasPrefix("- ") || trimmed.hasPrefix("* ") || trimmed.hasPrefix("+ ") {
                return indent + "•  " + trimmed.dropFirst(2)
            }
            if let hashes = trimmed.firstIndex(where: { $0 != "#" }), trimmed.hasPrefix("#"),
               trimmed[hashes] == " ", trimmed.distance(from: trimmed.startIndex, to: hashes) <= 6 {
                return "**" + trimmed[trimmed.index(after: hashes)...] + "**"
            }
            return line
        }
        var out = inline(lines.joined(separator: "\n"))
        linkBareURLs(&out)
        return out
    }

    static func inline(_ text: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace,
                                                              failurePolicy: .returnPartiallyParsedIfPossible)
        return (try? AttributedString(markdown: text, options: options)) ?? AttributedString(text)
    }

    private static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Agents often paste plain URLs; make them clickable (skipping ones already inside a link or code).
    static func linkBareURLs(_ a: inout AttributedString) {
        guard let detector else { return }
        let plain = String(a.characters)
        guard plain.contains(".") else { return }
        for match in detector.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)).reversed() {
            guard let url = match.url, url.scheme?.hasPrefix("http") == true,
                  let r = Range(match.range, in: plain),
                  let lower = AttributedString.Index(r.lowerBound, within: a),
                  let upper = AttributedString.Index(r.upperBound, within: a) else { continue }
            let slice = a[lower..<upper]
            if slice.runs.allSatisfy({ $0.link == nil && $0.inlinePresentationIntent?.contains(.code) != true }) {
                a[lower..<upper].link = url
            }
        }
    }
}

/// Message text: code blocks and tables laid out as such, and links with their website's icon.
struct RichText: View {
    @Environment(AppModel.self) private var model
    let text: String

    var body: some View {
        let blocks = MarkdownBlock.parse(model.shown(text))
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                switch block {
                case .text(let text): composed(text).textSelection(.enabled)
                case .code(let language, let code): CodeBlockView(language: language, code: code)
                case .table(let header, let alignments, let rows): TableView(header: header, alignments: alignments, rows: rows)
                }
            }
        }
    }

    private func composed(_ text: String) -> Text {
        let a = MessageRow.render(text)
        guard model.appearance.showLinkIcons, a.runs.contains(where: { $0.link != nil }) else { return Text(a) }
        var result = Text(verbatim: "")
        var segmentStart = a.startIndex
        var previous: URL?
        for run in a.runs {
            if let link = run.link, link != previous {
                if segmentStart < run.range.lowerBound {
                    result = Text("\(result)\(Text(AttributedString(a[segmentStart..<run.range.lowerBound])))")
                }
                let icon = model.favicons.icon(for: link).map { Image(nsImage: $0) } ?? Image(systemName: "globe")
                result = Text("\(result)\(Text(icon).baselineOffset(-2))\u{2009}")
                segmentStart = run.range.lowerBound
            }
            previous = run.link
        }
        return Text("\(result)\(Text(AttributedString(a[segmentStart...])))")
    }
}

/// "Replying to …" context above a message (Discord/Telegram replies, replies to routines).
private struct QuoteView: View {
    @Environment(AppModel.self) private var model
    let quote: ChatItem.Quote
    let onFill: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5).frame(width: 3)
                .opacity(0.6)
            VStack(alignment: .leading, spacing: 2) {
                Label(quote.routine.map { "Replying to \($0)" } ?? "Replying to",
                      systemImage: quote.routine == nil ? "arrowshape.turn.up.left.fill" : "clock.fill")
                    .font(.caption.weight(.semibold))
                Text(model.shown(quote.text).replacingOccurrences(of: "\n", with: " "))
                    .font(.callout)
                    .lineLimit(3)
            }
            .opacity(0.85)
        }
        .padding(8)
        .background(onFill ? AnyShapeStyle(.white.opacity(0.18)) : AnyShapeStyle(.fill.tertiary), in: .rect(cornerRadius: 10))
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Tool activity

/// Tool calls behind a reply: one quiet summary pill that opens into a list; each entry opens to
/// show exactly what was sent and what came back.
/// Hooks for the headless snapshot tool.
public enum CohortDebug {
    /// Open the tool-call list (and its first entry) instead of starting collapsed.
    public static var expandToolDetails = false
    /// Start videos and YouTube embeds playing (for headless snapshots).
    public static var autoplayMedia = false
    /// Scroll the open chat to its first message once loaded (for headless snapshots).
    public static var scrollToTop = false
}

struct ToolActivityView: View {
    let tools: [ChatItem.ToolActivity]
    @State private var expanded = CohortDebug.expandToolDetails

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.snappy(duration: 0.25)) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    if let running = tools.last(where: \.running) {
                        ProgressView().controlSize(.mini)
                        Text("Using \(ConversationState.toolLabel(running.name))…")
                    } else {
                        Image(systemName: failed > 0 ? "exclamationmark.triangle.fill" : "wrench.and.screwdriver")
                            .foregroundStyle(failed > 0 ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                        Text(summary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.fill.tertiary, in: .capsule)
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .help(expanded ? "Hide tool details" : "Show what the agent did")
            .accessibilityLabel(summary)
            .accessibilityHint("Shows each tool call")

            if expanded {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(tools.enumerated()), id: \.element.id) { index, tool in
                        if index > 0 { Divider().padding(.leading, 34) }
                        ToolRow(tool: tool, open: CohortDebug.expandToolDetails && index == 1)
                    }
                }
                .background(.fill.quaternary, in: .rect(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator, lineWidth: 0.5))
                .frame(maxWidth: 600, alignment: .leading)
                .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .topLeading)))
            }
        }
    }

    private var failed: Int { tools.filter(\.failed).count }

    private var summary: String {
        var names: [String] = []
        for t in tools where !names.contains(ConversationState.toolLabel(t.name)) { names.append(ConversationState.toolLabel(t.name)) }
        let count = tools.count == 1 ? String(localized: "Used 1 tool") : String(localized: "Used \(tools.count) tools")
        let shown = names.prefix(3).joined(separator: ", ") + (names.count > 3 ? "…" : "")
        let failures = failed > 0 ? " · \(failed) failed" : ""
        return "\(count) · \(shown)\(failures)"
    }
}

private struct ToolRow: View {
    @Environment(AppModel.self) private var model
    let tool: ChatItem.ToolActivity
    @State var open = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.snappy(duration: 0.2)) { open.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: Self.icon(for: tool.name))
                        .frame(width: 18)
                        .foregroundStyle(tool.failed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    Text(ConversationState.toolLabel(tool.name)).fontWeight(.medium)
                    if let s = argumentSummary {
                        Text(s).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                    }
                    Spacer(minLength: 6)
                    if tool.running {
                        ProgressView().controlSize(.mini)
                    } else if tool.failed {
                        Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).help("This tool call failed")
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
                .font(.callout)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)

            if open {
                VStack(alignment: .leading, spacing: 10) {
                    if let input = prettyInput { CodeBlock(title: "Input", text: input) }
                    if let output = prettyOutput { CodeBlock(title: "Output", text: output) }
                    if prettyInput == nil && prettyOutput == nil {
                        Text(tool.running ? "Still running…" : "No details were recorded for this call.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .padding(.leading, 26)
            }
        }
    }

    private var parsedArguments: [String: Any]? {
        guard let a = tool.arguments, let data = a.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private var argumentSummary: String? { rawArgumentSummary.map(model.shown) }
    private var prettyInput: String? { rawInput.map(model.shown) }
    private var prettyOutput: String? { rawOutput.map(model.shown) }

    /// The one argument that says what this call did: the command, query, URL or path.
    private var rawArgumentSummary: String? {
        if let args = parsedArguments {
            for key in ["command", "query", "q", "url", "path", "file_path", "pattern", "name", "skill", "action", "title", "prompt", "message", "text"] {
                if let v = args[key] as? String, !v.isEmpty {
                    return v.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
                }
            }
            return args.values.compactMap { $0 as? String }.first.map { String($0.prefix(120)) }
        }
        return tool.arguments.map { String($0.prefix(120)).replacingOccurrences(of: "\n", with: " ") }
    }

    private var rawInput: String? {
        guard let raw = tool.arguments, !raw.isEmpty else { return nil }
        if let args = parsedArguments {
            if args.count == 1, let command = args["command"] as? String { return command }
            if let data = try? JSONSerialization.data(withJSONObject: args, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
                return String(decoding: data, as: UTF8.self)
            }
        }
        return raw
    }

    private var rawOutput: String? {
        guard let raw = tool.result, !raw.isEmpty else { return nil }
        guard let data = raw.data(using: .utf8), let obj = try? JSONSerialization.jsonObject(with: data) else { return raw }
        if let dict = obj as? [String: Any] {
            if let output = dict["output"] as? String {
                var text = output
                if let code = dict["exit_code"] as? Int, code != 0 { text += "\n\n(exit code \(code))" }
                if let err = dict["error"] as? String, !err.isEmpty { text += "\n\nError: \(err)" }
                return text.isEmpty ? "(no output)" : text
            }
            if let content = dict["content"] as? String { return content }
        }
        if let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) {
            return String(decoding: pretty, as: UTF8.self)
        }
        return raw
    }

    static func icon(for name: String) -> String {
        let n = name.lowercased()
        let table: [(String, String)] = [
            ("terminal", "terminal"), ("shell", "terminal"), ("exec", "terminal"), ("process", "terminal"),
            ("search", "magnifyingglass"), ("browser", "globe"), ("web", "globe"), ("fetch", "globe"), ("url", "globe"),
            ("read", "doc.text"), ("write", "square.and.pencil"), ("patch", "square.and.pencil"), ("edit", "square.and.pencil"), ("file", "doc.text"),
            ("skill", "sparkles"), ("memory", "brain"), ("delegate", "person.2"), ("agent", "person.2"),
            ("send", "paperplane"), ("message", "paperplane"), ("image", "photo"), ("vision", "eye"),
            ("cron", "clock"), ("schedule", "clock"), ("remind", "clock"), ("todo", "checklist"), ("task", "checklist"),
            ("clarify", "questionmark.bubble"), ("mcp", "puzzlepiece.extension"), ("code", "chevron.left.forwardslash.chevron.right"),
        ]
        return table.first { n.contains($0.0) }?.1 ?? "wrench.and.screwdriver"
    }
}

private struct CodeBlock: View {
    let title: LocalizedStringKey
    let text: String
    @State private var showAll = false
    @State private var copied = false

    private static let limit = 2_500

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                    copied = true
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Copy")
            }
            Text(showAll || text.count <= Self.limit ? text : String(text.prefix(Self.limit)) + "…")
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.fill.quaternary, in: .rect(cornerRadius: 8))
            if text.count > Self.limit && !showAll {
                Button("Show All (\(text.count.formatted()) characters)") { showAll = true }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
    }
}

private struct TypingIndicator: View {
    var body: some View {
        Image(systemName: "ellipsis")
            .symbolEffect(.variableColor.iterative, options: .repeating)
            .font(.body.weight(.bold))
            .foregroundStyle(.secondary)
            .frame(height: 18)
            .accessibilityLabel("Agent is replying")
    }
}

struct Banner<Actions: View>: View {
    let text: String
    let systemImage: String
    let tint: Color
    @ViewBuilder var actions: Actions

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: systemImage).foregroundStyle(tint)
            Text(text).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 0)
            actions
        }
        .padding(10)
        .background(.fill.quaternary, in: .rect(cornerRadius: 10))
    }
}

extension Banner where Actions == EmptyView {
    init(text: String, systemImage: String, tint: Color) {
        self.init(text: text, systemImage: systemImage, tint: tint) { EmptyView() }
    }
}

struct Composer: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowState.self) private var window: WindowState?
    @Bindable var conversation: ConversationState
    var focused: FocusState<Bool>.Binding
    @State private var importing = false
    @State private var menu = SlashMenu()

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !conversation.draftAttachments.isEmpty || conversation.attachmentsLoading > 0 {
                AttachmentStrip(conversation: conversation)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
            HStack(alignment: .bottom, spacing: 8) {
                Button { importing = true } label: {
                    Image(systemName: "paperclip")
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 26, height: 26)
                        .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .disabled(conversation.agent.server == nil)
                .help(conversation.takesAnyFile
                      ? "Attach Files… (⇧⌘A)\nAny files or folders. You can also paste or drop them here."
                      : "Attach Files… (⇧⌘A)\nPictures, PDFs, documents and text files. You can also paste or drop them here.")
                .accessibilityLabel("Attach Files")
                if conversation.agent.server?.canPickModel == true { ModelMenu(conversation: conversation) }
                TextField(conversation.canSteer ? "Add instructions while \(conversation.agent.displayName) works" : "Message \(conversation.agent.displayName)", text: $conversation.draftText, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .font(.system(size: model.appearance.textSize))
                    .focused(focused)
                    .onSubmit(send)
                    .slashKeys(menu, pick: complete)
                    .padding(.vertical, 4)
                    .accessibilityLabel("Message")
                if canRun, conversation.isBusy {
                    Button(action: send) {
                        GlassSymbol(systemName: "arrow.up", tint: model.appearance.userBubble(bot: conversation.agent.tint), size: 26)
                    }
                    .buttonStyle(.plain)
                    .help("Run Command (Return)")
                    .accessibilityLabel("Run Command")
                } else if canSteer {
                    Button(action: conversation.steer) {
                        GlassSymbol(systemName: "arrow.turn.down.right", tint: model.appearance.userBubble(bot: conversation.agent.tint), size: 26)
                    }
                    .buttonStyle(.plain)
                    .help("Add to the Reply in Progress (Return)")
                    .accessibilityLabel("Add to the Reply in Progress")
                }
                if conversation.isBusy {
                    Button(action: conversation.stop) {
                        GlassSymbol(systemName: "stop.fill", tint: model.appearance.userBubble(bot: conversation.agent.tint),
                                    size: 26, glyphScale: 0.36)
                    }
                    .buttonStyle(.plain)
                    .help("Stop (⌘.)")
                    .accessibilityLabel("Stop")
                } else {
                    Button(action: send) {
                        if canSend {
                            GlassSymbol(systemName: "arrow.up", tint: model.appearance.userBubble(bot: conversation.agent.tint), size: 26)
                                .transition(.scale(0.8).combined(with: .opacity))
                        } else {
                            Image(systemName: "arrow.up.circle.fill").font(.system(size: 26))
                                .foregroundStyle(.quaternary)
                                .frame(width: 26, height: 26)
                        }
                    }
                    .animation(.snappy(duration: 0.2), value: canSend)
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .help("Send (Return)")
                    .accessibilityLabel("Send")
                }
            }
            if let error = conversation.attachmentError {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(error).lineLimit(4).help(error)
                    Spacer(minLength: 0)
                    Button { withAnimation(.smooth) { conversation.attachmentError = nil } } label: {
                        Image(systemName: "xmark").font(.caption2.weight(.bold))
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Dismiss")
                }
                .font(.caption)
                .padding(.leading, 34)
                .transition(.opacity)
            }
        }
        .animation(.snappy(duration: 0.25), value: conversation.draftAttachments.isEmpty && conversation.attachmentsLoading == 0)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular.interactive(), in: .rect(cornerRadius: 20))
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
        .padding(.top, 6)
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
        .background { PasteInterceptor(handle: paste) }
        .overlay(alignment: .top) {
            // Nothing tall, so the menu grows up from the composer's top edge.
            Color.clear.frame(height: 0).overlay(alignment: .bottom) {
                if menu.isOpen {
                    SlashMenuList(menu: menu, tint: conversation.agent.tint, pick: pick)
                        .glassEffect(.regular, in: .rect(cornerRadius: 14))
                        .padding(.horizontal, 20)
                        .frame(maxWidth: 820)
                        .transition(.opacity)
                }
            }
        }
        .animation(.smooth(duration: 0.12), value: menu.isOpen)
        .onChange(of: conversation.draftText, initial: true) { updateMenu() }
        .onChange(of: conversation.agent.commands) { updateMenu() }
        .onChange(of: window?.attaching) {
            guard window?.attaching == true else { return }
            window?.attaching = false
            importing = true
        }
        .onChange(of: conversation.isBusy) { updateMenu() }
        .fileImporter(isPresented: $importing, allowedContentTypes: conversation.takesAnyFile ? [.item, .folder] : [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { conversation.attach(urls) }
            focused.wrappedValue = true
        }
        .fileDialogMessage(conversation.takesAnyFile ? "Attach any files or folders" : "Attach pictures, PDFs, documents or text files")
        .fileDialogConfirmationLabel("Attach")
    }

    private var canSend: Bool { conversation.canSend }

    /// Mid-reply, what you type is added to the reply in progress. Files wait for the next message.
    private var canSteer: Bool {
        conversation.canSteer && conversation.draftAttachments.isEmpty
            && !conversation.draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canRun: Bool { conversation.typedCommand != nil }

    private func updateMenu() {
        let text = conversation.draftText
        if text.hasPrefix("/") {
            Task {
                await model.loadCommands(conversation.agent)
                if text.lowercased().hasPrefix("/model") { await model.loadModelOptions(conversation.agent) }
                menu.update(conversation.draftText, conversation.slashCommands)
            }
        }
        menu.update(text, text.hasPrefix("/") ? conversation.slashCommands : [])
    }

    /// Tab: fill in the rest, ready for what follows.
    private func complete(_ s: SlashSuggestion) {
        conversation.draftText = s.line + (s.option == nil && s.command.takesArgument ? " " : "")
        focused.wrappedValue = true
    }

    /// Return or a click: run it, or fill it in if it needs more.
    private func pick(_ s: SlashSuggestion) {
        if s.isOpenEnded { return complete(s) }
        conversation.draftText = s.line
        conversation.send()
        focused.wrappedValue = true
    }

    private func send() {
        if menu.isOpen, let s = menu.current { return pick(s) }
        if canRun { return conversation.send() }
        if conversation.isBusy {
            if canSteer { conversation.steer() }
        } else if canSend { conversation.send() }
    }

    /// Files or a picture on the clipboard: attach them. Plain text pastes as usual. Only when the
    /// message field is focused, or no other text field is (a search field keeps its own paste).
    private func paste(in window: NSWindow) -> Bool {
        guard conversation.agent.server != nil else { return false }
        guard focused.wrappedValue || !(window.firstResponder is NSText) else { return false }
        guard conversation.attach(from: .general) else { return false }
        focused.wrappedValue = true
        return true
    }
}
