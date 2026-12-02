import Foundation
import HermesKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

public struct ChatItem: Identifiable, Equatable {
    /// `.event` rows are small centred lines (model changed, background work finished…).
    /// `.command` is what came of a slash command; it isn't part of the chat and only shows here.
    public enum Role: Equatable { case user, assistant, event, command }
    public var id: String
    public var role: Role
    public var text: String
    public var date: Date?
    public var imageCount = 0
    /// Tool calls made while producing this reply (shown collapsed above it).
    public var tools: [ToolActivity] = []
    public var isStreaming = false
    /// A routine's result mirrored into the chat ("[Cron delivery: …]"), shown on the agent's side.
    public var routine: String?
    /// The message this one replies to (Discord/Telegram reply context).
    public var quote: Quote?
    /// Sent from this Mac and not yet confirmed by a server reload.
    public var isLocal = false
    /// Photos, videos, YouTube links and attachments shown under the bubble.
    public var media: [MediaRef] = []
    public var event: TimelineEvent?
    /// Why this message didn't reach the server (it can be sent again).
    public var failure: HermesError?
    public var command: CommandResult?

    public struct CommandResult: Equatable {
        /// As typed: "/status".
        public var line: String
        public var running = false
        public var failed = false
        /// It isn't a command here, so it may have been meant as a message.
        public var sendable = false
    }

    public struct Quote: Equatable {
        public var text: String
        public var routine: String?
    }

    public struct ToolActivity: Equatable, Identifiable {
        public var id: String
        public var name: String
        public var running: Bool
        public var failed = false
        /// Raw JSON arguments, as the model sent them.
        public var arguments: String?
        /// What the tool returned (truncated for display).
        public var result: String?
    }
}

extension ChatItem {
    /// For headless snapshots.
    public init(id: String, role: Role, text: String) {
        self.init(id: id, role: role, text: text, date: nil)
    }
}

/// A message sent from this Mac and the reply to it, kept until the server's transcript has both.
/// Nothing you typed is ever dropped because a reload came back without it.
struct LocalTurn {
    /// Also the id of your bubble.
    let id: String
    var message: OutgoingMessage
    /// Attached pictures on disk, shown in the bubble until the server has the turn.
    let previews: [URL]
    /// What was in the composer, for starting a new chat with it.
    var draftText: String
    var attachments: [ComposerAttachment] = []
    /// Files already on the server, so sending again doesn't upload them twice.
    var uploaded: [UUID: String] = [:]
    /// The message says where they are.
    var mentioned = false
    /// What your bubble says, where that isn't what was sent: "/plan the trip" for the prompt it stands for.
    var display: String?
    /// The transcript rows that were there when it was sent; nil if history hadn't loaded.
    var baseline: Set<String>?
    /// The newest of those rows.
    var anchor: String?
    /// Makes a re-sent run land on the same run instead of starting a second one.
    var key = "cohort-\(UUID().uuidString)"
    var model: ModelChoice?
    /// Bubbles still shown from here; nil once the transcript has them.
    var user: ChatItem?
    var reply: ChatItem?
    /// Messages added while the agent worked.
    var steers: [ChatItem] = []
    /// The transcript row that is this message.
    var userRow: String?
    /// The server took it.
    var accepted = false
    /// The server said no, so it can't be in the transcript.
    var refused = false
    var finished = false
}

/// What came of a slash command, and where in the chat it belongs.
struct CommandNote {
    var item: ChatItem
    /// The message it came after, until the transcript has that message's reply.
    var afterTurn: String?
    /// The transcript row it came after.
    var anchor: String?
}

@Observable
public final class ConversationState {
    public enum Phase: Equatable { case idle, loading, sending, failed(HermesError) }

    public let agent: AgentState
    public private(set) var sessionID: String?
    public var items: [ChatItem] = []
    public var phase: Phase = .idle
    public var draftText = ""
    /// Pictures and documents waiting to go with the next message.
    public var draftAttachments: [ComposerAttachment] = []
    /// Files still being read or scaled down.
    public private(set) var attachmentsLoading = 0
    /// Why the last file couldn't be attached (shown under the composer for a few seconds).
    public var attachmentError: String?
    /// Server-side activity line while a turn runs ("Using web_search…").
    public var activity: String?
    /// More history exists before the first loaded message.
    public private(set) var hasEarlier = false
    public private(set) var loadingEarlier = false
    public private(set) var isLoaded = false
    @ObservationIgnored private(set) var serverMessages: [HermesMessage] = []
    @ObservationIgnored private(set) var sendTask: Task<Void, Never>?
    @ObservationIgnored private var syncing = false
    @ObservationIgnored private var syncAgain = false
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Messages from this Mac the transcript doesn't have yet, oldest first.
    @ObservationIgnored private var turns: [LocalTurn] = []
    @ObservationIgnored private var notes: [CommandNote] = []
    /// A new chat being created on the server.
    @ObservationIgnored private var creating: Task<String, Error>?
    /// Transcript rows already matched to a message sent from here.
    @ObservationIgnored private var claimedRows: Set<String> = []
    /// What Retry sends again.
    @ObservationIgnored private var failedTurn: LocalTurn?
    /// The run being followed, once the server has given it an id.
    public private(set) var runID: String?
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var submitting = false
    /// Approvals and questions the agent is waiting on.
    public private(set) var prompts: [RunPrompt] = []
    /// Prompts whose answer is on its way.
    public private(set) var answering: Set<String> = []
    public var promptError: String?
    @ObservationIgnored private var answered: Set<String> = []
    /// Following a server-side run, which can be steered (a streamed chat can't).
    private var followingRun = false
    /// A run Hermes lost track of. It holds this chat until it's acknowledged.
    @ObservationIgnored private var unresolvedRun: (id: String, status: HermesClient.RunStatus)?
    /// The server refused a message here: the chat belongs to another platform.
    private var refusedByServer = false
    /// The model picked for this chat, if any.
    public private(set) var model: ModelChoice?
    @ObservationIgnored private var attachChain: Task<Void, Never>?
    @ObservationIgnored private(set) weak var app: AppModel?
    /// What the agent has streamed so far, before media is pulled out of it.
    @ObservationIgnored private var streamRaw: [String: String] = [:]
    /// Replies whose streamed text has a hole (events the server no longer had).
    @ObservationIgnored private var gaps: Set<String> = []
    @ObservationIgnored private var errorClearTask: Task<Void, Never>?

    static let pageSize = 200
    static let syncPageSize = 100
    /// How often to ask a run for prompts its event stream may not carry.
    static var promptPollInterval: Duration = .seconds(3)

    init(agent: AgentState, sessionID: String?, app: AppModel) {
        self.agent = agent
        self.sessionID = sessionID
        self.app = app
        if let sessionID { model = app.chosenModel(agent, sessionID: sessionID) }
    }

    public var isBusy: Bool { phase == .sending }
    /// Hermes won't take messages here from an API key: the chat started on another platform.
    /// (A gateway sign-in can write anywhere.)
    public var isReadOnly: Bool {
        guard sessionID != nil else { return false }
        return refusedByServer || agent.server?.accepts(messagesTo: session) == false
    }
    /// Nothing typed, attached or waiting here would be lost by starting another chat.
    var isDisposable: Bool {
        draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && draftAttachments.isEmpty && attachmentsLoading == 0
            && (sessionID != nil || turns.isEmpty && notes.isEmpty)
    }
    public var session: HermesSession? { agent.allSessions.first { $0.id == sessionID } }
    public var title: String {
        if let t = session?.title, !t.isEmpty { return Self.oneLine(t) }
        guard sessionID != nil else { return "New Chat" }
        guard let first = items.first(where: { $0.role == .user }) else { return "Chat" }
        if !first.text.isEmpty { return String(Self.oneLine(first.text).prefix(40)) }
        if case .attachedFile(let name, _)? = first.media.first(where: { if case .attachedFile = $0 { true } else { false } }) { return name }
        return first.media.isEmpty ? "Chat" : "Photo"
    }

    private static func oneLine(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    /// Load the newest page of history once. Whatever is being sent meanwhile stays on screen.
    public func loadIfNeeded() async {
        if isLoaded { return }
        if let loadTask { return await loadTask.value }
        // Its own task: leaving the chat shouldn't turn a half-done load into an error.
        let task = Task { await load() }
        loadTask = task
        await task.value
        loadTask = nil
    }

    /// The chat came on screen.
    func opened() async {
        await loadIfNeeded()
        if isLoaded { app?.markSeenIfDisplayed(self) }
    }

    private func load() async {
        guard let id = sessionID else { isLoaded = true; return }
        guard let server = agent.server else { return }   // not connected yet: try again when it is
        guard server.canBrowseHistory else { isLoaded = true; return }
        if phase == .idle { phase = .loading }
        do {
            let page = try await agent.client.messages(sessionID: id, limit: Self.pageSize)
            serverMessages = page.messages
            hasEarlier = page.hasEarlier
            isLoaded = true
            rebuild()
            if phase == .loading { phase = .idle }
            app?.markSeenIfDisplayed(self)
        } catch let e as HermesError {
            if phase == .loading { phase = .failed(e) }
        } catch {
            if phase == .loading { phase = .failed(.decoding(error.localizedDescription)) }
        }
    }

    /// A chat Cohort just created: nothing on the server to load yet.
    func markLoaded() { isLoaded = true }

    public func reload() async {
        guard !isBusy else { return }
        phase = .idle
        isLoaded = false
        await loadIfNeeded()
    }

    /// Fetch the page before the oldest loaded message.
    public func loadEarlier() async {
        guard let id = sessionID, hasEarlier, !loadingEarlier else { return }
        loadingEarlier = true
        defer { loadingEarlier = false }
        guard let page = try? await agent.client.messages(sessionID: id, limit: Self.pageSize, offset: serverMessages.count) else { return }
        let known = Set(serverMessages.map(\.id))
        let earlier = page.messages.filter { !known.contains($0.id) }
        serverMessages = earlier + serverMessages
        hasEarlier = page.hasEarlier
        // They were there all along: a message sent since can't be one of them.
        for i in turns.indices { turns[i].baseline?.formUnion(earlier.map(\.id)) }
        rebuild()
    }

    /// Pull in messages that arrived from elsewhere (Discord, a cron delivery, another device).
    /// New messages animate in; replacing our own optimistic bubbles does not.
    func sync() async {
        guard isLoaded, !isBusy, let id = sessionID, agent.server?.canBrowseHistory != false else { return }
        // Something changed while a sync was already reading: look again when it's done.
        if syncing { syncAgain = true; return }
        syncing = true
        defer { syncing = false }
        repeat {
            syncAgain = false
            await syncOnce(id)
        } while syncAgain && !isBusy
    }

    private func syncOnce(_ id: String) async {
        var known = Set(serverMessages.map(\.id))
        var fresh: [HermesMessage] = []
        var offset = 0
        var reachedKnown = false
        var more = false
        // One turn can add hundreds of rows (two per tool call), so page back to what we have.
        for _ in 0..<30 {
            guard let page = try? await agent.client.messages(sessionID: id, limit: Self.syncPageSize, offset: offset), !isBusy else { return }
            let seen = Set(fresh.map(\.id))
            let new = page.messages.filter { !known.contains($0.id) && !seen.contains($0.id) }
            reachedKnown = page.messages.contains { known.contains($0.id) }
            fresh = new + fresh
            offset += page.messages.count
            more = page.hasEarlier && !new.isEmpty
            if reachedKnown || !more { break }
        }
        // "Load Earlier" may have run while we waited.
        known = Set(serverMessages.map(\.id))
        fresh.removeAll { known.contains($0.id) }
        guard !fresh.isEmpty || !turns.isEmpty else { return }
        if more && !reachedKnown {
            // Too far behind to join up: show the newest rows, and the rest under Load Earlier.
            serverMessages = fresh
            hasEarlier = true
        } else {
            serverMessages.append(contentsOf: fresh)
        }
        if turns.isEmpty {
            withAnimation(.spring(duration: 0.45, bounce: 0.25)) { rebuild() }
        } else {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { rebuild() }
        }
    }

    // MARK: Transcript + local turns

    /// Lay the transcript out again, with the bubbles it doesn't have yet in their places.
    private func rebuild() {
        for i in turns.indices {
            // The live reply is edited in place while it streams.
            if let id = turns[i].reply?.id, let live = items.last(where: { $0.id == id }) { turns[i].reply = live }
        }
        settleTurns()
        var built = Self.items(from: shownMessages)
        if let app {
            for i in built.indices where built[i].role == .user {
                if let shown = app.sentAs(built[i].text) { built[i].text = shown }
            }
        }
        guard !turns.isEmpty || !notes.isEmpty else { items = built; return }
        let rowIndex = Dictionary(serverMessages.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
        func row(of item: ChatItem) -> Int { rowIndex[item.id] ?? serverMessages.count }
        func firstItem(fromRow r: Int) -> Int { built.firstIndex { row(of: $0) >= r } ?? built.count }
        var inserts: [Int: [ChatItem]] = [:]
        for note in notes where !turns.contains(where: { $0.id == note.afterTurn }) {
            // Compressing or taking back may have replaced the row it came after.
            let said = note.item.date ?? .distantPast
            let row = note.anchor == nil ? -1 : rowIndex[note.anchor!] ?? serverMessages.lastIndex { ($0.timestamp?.date ?? .distantPast) <= said } ?? -1
            let at = firstItem(fromRow: row + 1)
            inserts[at, default: []].append(note.item)
        }
        for turn in turns {
            let at: Int
            if !turn.finished { at = built.count }
            else if let u = turn.userRow.flatMap({ rowIndex[$0] }) { at = firstItem(fromRow: turnEnd(after: u)) }
            else if let a = turn.anchor.flatMap({ rowIndex[$0] }) { at = firstItem(fromRow: a + 1) }
            else { at = turn.baseline?.isEmpty == true ? 0 : built.count }
            inserts[at, default: []] += [turn.user].compactMap { $0 } + turn.steers + [turn.reply].compactMap { $0 }
                + notes.filter { $0.afterTurn == turn.id }.map(\.item)
        }
        var out: [ChatItem] = []
        for i in 0...built.count {
            out += inserts[i] ?? []
            if i < built.count { out.append(built[i]) }
        }
        items = out
    }

    /// The row after the last one of the turn that starts at row `u`.
    private func turnEnd(after u: Int) -> Int {
        serverMessages[(u + 1)...].firstIndex { $0.role == "user" && $0.isConversational && $0.display_kind != "steer" && !Self.isCopy($0, of: serverMessages[u]) }
            ?? serverMessages.count
    }

    /// Compacting a chat makes new copies of the messages it keeps, and Hermes lists your old ones beside them.
    static func isCopy(_ m: HermesMessage, of other: HermesMessage) -> Bool {
        m.role == other.role && m.timestamp != nil && m.timestamp?.date == other.timestamp?.date
            && m.text.trimmingCharacters(in: .whitespacesAndNewlines) == other.text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Let go of bubbles the transcript now has.
    private func settleTurns() {
        // Messages the server took get first pick, so an identical one that failed can't claim their row.
        for i in turns.indices.sorted(by: { turns[$0].accepted && !turns[$1].accepted }) {
            let turn = turns[i]
            func isNew(_ m: HermesMessage) -> Bool { turn.baseline?.contains(m.id) != true && !claimedRows.contains(m.id) }
            func matches(_ m: HermesMessage, _ raw: String) -> Bool { m.role == "user" && isNew(m) && Self.sameText(m, raw) }
            if turn.user != nil, !turn.refused, turn.accepted || turn.baseline != nil {
                let row = turn.baseline == nil ? serverMessages.last { matches($0, turn.message.text) }
                                               : serverMessages.first { matches($0, turn.message.text) }
                if let row {
                    claimedRows.insert(row.id)
                    turns[i].userRow = row.id
                    turns[i].user = nil
                }
            }
            for steer in turn.steers {
                if let row = serverMessages.last(where: { matches($0, steer.text) }) {
                    claimedRows.insert(row.id)
                    turns[i].steers.removeAll { $0.id == steer.id }
                }
            }
            if turn.finished, let reply = turns[i].reply, let u = turns[i].userRow.flatMap({ id in serverMessages.firstIndex { $0.id == id } }) {
                let rows = serverMessages[(u + 1)..<turnEnd(after: u)].filter { $0.role == "assistant" }
                let hasAnswer = rows.contains { ($0.tool_calls ?? []).isEmpty && $0.isConversational }
                if hasAnswer || (reply.text.isEmpty && !rows.isEmpty) { turns[i].reply = nil }
            }
        }
        for i in notes.indices {
            guard let u = turns.first(where: { $0.id == notes[i].afterTurn })?.userRow,
                  let row = serverMessages.firstIndex(where: { $0.id == u }) else { continue }
            notes[i].anchor = serverMessages[turnEnd(after: row) - 1].id
        }
        turns.removeAll { $0.finished && $0.user == nil && $0.reply == nil && $0.steers.isEmpty }
    }

    /// Is this row the message `raw`? Compared without the framing and attachments Hermes adds, and
    /// only as far as Hermes keeps it.
    private static func sameText(_ m: HermesMessage, _ raw: String) -> Bool {
        func plain(_ s: String) -> String {
            String(MessageContent.extract(MessageWrapper.parse(s).body).text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(4_000))
        }
        let a = plain(m.text), b = plain(raw)
        // A picture on its own has no text to compare.
        if b.isEmpty { return a.isEmpty || a == "[screenshot]" || m.imageCount > 0 }
        return a == b
    }

    private func turnIndex(_ id: String) -> Int? { turns.firstIndex { $0.id == id } }

    // MARK: Transcript → bubbles

    /// Fold raw rows into bubbles: tool calls (with their results) collapse onto the next reply,
    /// cron deliveries move to the agent's side, reply framing becomes a quote.
    static func items(from messages: [HermesMessage]) -> [ChatItem] {
        var out: [ChatItem] = []
        var pending: [ChatItem.ToolActivity] = []
        var yours: HermesMessage?
        for m in messages {
            if m.display_kind == "hidden" { continue }
            if m.role == "user" {
                if let yours, isCopy(m, of: yours) { continue }
                yours = m
            }
            if let event = m.timelineEvent {
                out.append(ChatItem(id: m.id, role: .event, text: event.text, date: m.timestamp?.date, event: event))
                continue
            }
            if m.role == "assistant", let calls = m.tool_calls, !calls.isEmpty {
                pending += calls.map {
                    .init(id: $0.id ?? UUID().uuidString, name: $0.function?.name ?? "tool", running: false, arguments: $0.function?.arguments)
                }
            }
            if m.role == "tool" {
                let i = pending.lastIndex { $0.id == m.tool_call_id }
                    ?? pending.lastIndex { $0.name == m.tool_name && $0.result == nil }
                if let i {
                    pending[i].result = String(m.text.prefix(24_000))
                    pending[i].failed = Self.looksFailed(m.text)
                }
                continue
            }
            guard m.isConversational else { continue }
            let wrapper = m.role == "user" ? MessageWrapper.parse(m.text) : MessageWrapper(kind: .plain, body: GatewayFraming.withoutSummary(m.text))
            let content = MessageContent.extract(wrapper.body)
            var item = ChatItem(id: m.id, role: m.role == "user" ? .user : .assistant, text: content.text,
                                date: m.timestamp?.date, imageCount: max(0, m.imageCount - m.imageURLs.count))
            item.media = m.imageURLs.compactMap { URL(string: $0) }.map(MediaRef.image) + content.media
            if item.text.isEmpty && item.media.isEmpty && item.imageCount == 0 { continue }
            switch wrapper.kind {
            case .plain: break
            case .cronDelivery(let job):
                item.role = .assistant
                item.routine = job
                out.append(item)
                continue   // a mirrored delivery doesn't consume the turn's tool calls
            case .reply(let quote, let routine):
                item.quote = .init(text: quote, routine: routine)
            }
            if item.role == .assistant {
                item.tools = pending
            }
            pending = []
            out.append(item)
        }
        if !pending.isEmpty {
            out.append(ChatItem(id: "trailing-tools", role: .assistant, text: "", tools: pending))
        }
        // One id, one row. A server can send a row twice, and two rows without ids that say the same
        // thing get the same one made up for them; a list with two alike isn't sure which is which.
        var seen: [String: Int] = [:]
        for i in out.indices {
            let count = seen[out[i].id, default: 0] + 1
            seen[out[i].id] = count
            if count > 1 { out[i].id += "#\(count)" }
        }
        return out
    }

    /// Tool results are JSON blobs; treat a non-zero exit code or a non-empty error as a failure.
    static func looksFailed(_ result: String) -> Bool {
        guard result.hasPrefix("{"), let data = result.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        if let code = obj["exit_code"] as? Int, code != 0 { return true }
        if let err = obj["error"] {
            if let s = err as? String { return !s.isEmpty }
            return !(err is NSNull)
        }
        if let ok = obj["success"] as? Bool { return !ok }
        return false
    }

    // MARK: Sending

    public var canSend: Bool {
        agent.server != nil && attachmentsLoading == 0 && !isReadOnly
            && (!draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draftAttachments.isEmpty)
    }

    public func send() {
        if runTypedCommand() { return }
        if isBusy { return steer() }
        sendDraft()
    }

    /// Send what's in the composer, whatever it starts with.
    func sendDraft() {
        guard canSend, !isBusy else { return }
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = draftAttachments
        let message = Self.compose(text, attachments)
        guard !message.isTooLong else {
            showAttachmentError("This message is longer than the 64 KB of text Hermes accepts, and the rest would be cut off. Shorten it or remove a file.")
            return
        }
        draftText = ""
        draftAttachments = []
        attachmentError = nil
        start(newTurn(message, draftText: text, attachments: attachments))
    }

    /// Send `text` as the next turn. Where the server supports runs, the turn runs on the server
    /// independently of Cohort: switching chats, dropping the connection or quitting doesn't stop it.
    public func send(_ text: String) {
        start(newTurn(OutgoingMessage(text: text), draftText: text))
    }

    private func newTurn(_ message: OutgoingMessage, draftText: String, attachments: [ComposerAttachment] = []) -> LocalTurn {
        LocalTurn(id: UUID().uuidString, message: message, previews: attachments.compactMap {
            if case .image(_, let file, _) = $0.payload { file } else { nil }
        }, draftText: draftText, attachments: attachments)
    }

    /// Send what a command stands for, with whatever was attached.
    func send(_ message: String, display: String, attachments: [ComposerAttachment]) {
        var turn = newTurn(Self.compose(message, attachments), draftText: display, attachments: attachments)
        // A skill's message says itself what was typed.
        if !SlashCommand.isSkillMessage(message), message != display {
            turn.display = display
            app?.remember(sent: MessageContent.extract(MessageWrapper.parse(turn.message.text).body).text, as: display)
        }
        start(turn)
    }

    private func start(_ new: LocalTurn) {
        guard !isBusy, let server = agent.server, !new.message.isEmpty || new.attachments.contains(where: { $0.upload != nil }) else { return }
        var turn = new
        var item = ChatItem(id: turn.id, role: .user, text: "", date: .now, isLocal: true)
        let content = MessageContent.extract(MessageWrapper.parse(turn.message.text).body)
        item.text = turn.display ?? content.text
        item.media = turn.previews.map(MediaRef.image) + content.media
        // Until they're on the server, and the message says where.
        if !turn.mentioned { item.media += turn.attachments.filter { $0.upload != nil }.map { .attachedFile(name: $0.name, kind: $0.kind) } }
        turn.user = item
        turn.baseline = isLoaded ? Set(serverMessages.map(\.id)) : nil
        turn.anchor = serverMessages.last?.id
        turn.model = model
        turns.append(turn)
        failedTurn = nil
        stopRequested = false
        withAnimation(.spring(duration: 0.4, bounce: 0.2)) { rebuild() }
        phase = .sending
        sendTask = Task { await run(turn.id, server: server) }
    }

    /// Documents first (models answer long-context questions better with the question last), then
    /// what was typed. Pictures go as separate parts.
    static func compose(_ text: String, _ attachments: [ComposerAttachment]) -> OutgoingMessage {
        var blocks: [String] = []
        var images: [String] = []
        for a in attachments {
            switch a.payload {
            case .image(let url, _, _): images.append(url)
            case .file: break   // named once it's on the server
            case .document(let body, let note): blocks.append(OutgoingMessage.attachedFileBlock(name: a.name, body: body, note: note))
            }
        }
        if !text.isEmpty { blocks.append(text) }
        return OutgoingMessage(text: blocks.joined(separator: "\n\n"), imageDataURLs: images)
    }

    // MARK: Attachments

    static let maxImages = 10

    /// Over a sign-in Hermes takes any file. With an API key, only pictures and text.
    public var takesAnyFile: Bool { agent.account.signIn != nil }

    /// Characters of text a new document may still use, leaving room to type.
    var textBudget: Int {
        OutgoingMessage.maxTextLength - max(4_000, OutgoingMessage.length(draftText) + 1_000)
            - draftAttachments.reduce(0) { $0 + $1.textLength }
    }

    /// One file at a time, so each sees how much room the one before it left.
    private func enqueue(_ work: @escaping () async -> Void) {
        let previous = attachChain
        attachChain = Task {
            await previous?.value
            await work()
        }
    }

    public func attach(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let asFile = takesAnyFile
        attachmentsLoading += urls.count
        enqueue { [self] in
            for url in urls {
                let budget = textBudget
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try AttachmentLoader.load(url: url, textBudget: budget, asFile: asFile) }
                }.value
                attachmentsLoading -= 1
                accept(result, name: url.lastPathComponent)
            }
        }
    }

    public func attach(imageData data: Data, name: String) {
        attachmentsLoading += 1
        enqueue { [self] in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try AttachmentLoader.load(imageData: data, name: name) }
            }.value
            attachmentsLoading -= 1
            accept(result, name: name)
        }
    }

    /// Items dropped on the chat: Finder files, or pictures dragged out of a browser or Photos.
    public func attach(_ providers: [NSItemProvider]) {
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                attachmentsLoading += 1
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    Task { @MainActor in
                        self.attachmentsLoading -= 1
                        if let url { self.attach([url]) }
                    }
                }
            } else if let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .image) == true }) {
                attachmentsLoading += 1
                let name = (provider.suggestedName ?? "Image") + "." + (UTType(type)?.preferredFilenameExtension ?? "png")
                _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                    Task { @MainActor in
                        self.attachmentsLoading -= 1
                        if let data { self.attach(imageData: data, name: name) }
                        else { self.showAttachmentError(AttachmentFailure(name: name, reason: "the picture couldn’t be read.").message) }
                    }
                }
            } else if let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true }) {
                // Not a file yet: dragged out of Mail, a browser or another app that only promises one.
                attachmentsLoading += 1
                let ext = UTType(type)?.preferredFilenameExtension
                var name = provider.suggestedName ?? "File"
                if let ext, (name as NSString).pathExtension.isEmpty { name += "." + ext }
                _ = provider.loadFileRepresentation(forTypeIdentifier: type) { [name] url, _ in
                    // It's gone when this returns.
                    let copy = url.flatMap { AttachmentLoader.keep($0, name: name) }
                    Task { @MainActor in
                        self.attachmentsLoading -= 1
                        if let copy { self.attach([copy]) }
                        else { self.showAttachmentError(AttachmentFailure(name: name, reason: "it couldn’t be read.").message) }
                    }
                }
            }
        }
    }

    /// Attach the files or picture on `pasteboard`. False when it only holds text (paste that instead).
    @discardableResult
    public func attach(from pasteboard: NSPasteboard) -> Bool {
        switch PastedAttachments.read(pasteboard) {
        case .files(let urls): attach(urls)
        case .image(let data, let name): attach(imageData: data, name: name)
        case nil: return false
        }
        return true
    }

    public func removeAttachment(_ id: ComposerAttachment.ID) {
        draftAttachments.first { $0.id == id }?.discard()
        withAnimation(.snappy(duration: 0.2)) { draftAttachments.removeAll { $0.id == id } }
    }

    private func accept(_ result: Result<ComposerAttachment, Error>, name: String) {
        switch result {
        case .failure(let failure as AttachmentFailure):
            showAttachmentError(failure.message)
        case .failure(let error):
            showAttachmentError(AttachmentFailure(name: name, reason: error.localizedDescription).message)
        case .success(let attachment):
            if attachment.isImage, draftAttachments.filter(\.isImage).count >= Self.maxImages {
                showAttachmentError("You can send up to \(Self.maxImages) pictures in one message.")
                return
            }
            if attachment.upload != nil, draftAttachments.count(where: { $0.upload != nil }) >= OutgoingMessage.maxFiles {
                showAttachmentError("You can send up to \(OutgoingMessage.maxFiles) files in one message.")
                return
            }
            let total = draftAttachments.reduce(attachment.requestBytes) { $0 + $1.requestBytes } + draftText.utf8.count
            // A gateway takes each picture by itself.
            if !takesAnyFile, total > OutgoingMessage.maxRequestBytes {
                showAttachmentError(AttachmentFailure(name: attachment.name,
                    reason: "Hermes accepts up to 10 MB per message, and this would go over. Send it in a separate message.").message)
                return
            }
            withAnimation(.snappy(duration: 0.25)) { draftAttachments.append(attachment) }
        }
    }

    func showAttachmentError(_ message: String) {
        withAnimation(.smooth) { attachmentError = message }
        errorClearTask?.cancel()
        errorClearTask = Task {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth) { self.attachmentError = nil }
        }
    }

    /// Pick up a run this chat started before Cohort quit (or before the connection dropped).
    /// False if the chat is busy with something else.
    func resume(_ pending: PendingRun) -> Bool {
        guard !isBusy else { return false }
        phase = .sending
        stopRequested = false
        sendTask = Task {
            await loadIfNeeded()
            do {
                let status = try await agent.client.runStatus(pending.runID)
                if !status.isActive, !status.isUnknown {
                    // Finished while Cohort was closed: the reply is already in the transcript.
                    phase = .idle
                    app?.runEnded(pending.runID)
                    await app?.turnFinished(self)
                    return
                }
            } catch {
                // Can't tell yet. Following it keeps asking until the server answers.
            }
            let shown = MessageContent.extract(pending.userText)
            var turn = newTurn(OutgoingMessage(text: pending.userText), draftText: pending.userText)
            var item = ChatItem(id: turn.id, role: .user, text: shown.text, date: pending.startedAt, isLocal: true)
            item.media = shown.media
            turn.user = item
            turn.accepted = true
            let replyID = UUID().uuidString
            turn.reply = ChatItem(id: replyID, role: .assistant, text: "", date: .now, isStreaming: true, isLocal: true)
            turns.append(turn)
            rebuild()
            runID = pending.runID
            await finishTurn(turn.id, replyID: replyID) {
                try await self.follow(runID: pending.runID, replyID: replyID)
            }
        }
        return true
    }

    // MARK: Retry

    /// Retry would send something again (rather than there only being history to reload).
    public var canRetry: Bool {
        if case .failed(.readOnlyChat) = phase { return false }
        if case .failed = phase { return failedTurn != nil }
        return false
    }

    /// Send the message that failed again, exactly as it was. The composer isn't touched.
    public func retry() {
        guard canRetry, let turn = failedTurn else { return }
        resend(turn)
    }

    /// Send one undelivered message again.
    public func retry(_ itemID: String) {
        guard let i = turnIndex(itemID) else { return }
        resend(turns[i])
    }

    private func resend(_ old: LocalTurn) {
        guard !isBusy, !isReadOnly, agent.server != nil else { return }
        var turn = newTurn(old.message, draftText: old.draftText, attachments: old.attachments)
        turn.display = old.display
        turn.uploaded = old.uploaded
        turn.mentioned = old.mentioned
        // The server may have taken it without us hearing back: the same key can't start it twice.
        if !old.accepted && !old.refused && old.model == model { turn.key = old.key }
        // A message that did get through stays, with whatever reply it got.
        if let i = turnIndex(old.id), turns[i].userRow == nil { turns.remove(at: i) }
        start(turn)
    }

    /// Take what's waiting in `other`'s composer, or the message it couldn't send.
    func takeOver(from other: ConversationState) {
        if let i = other.turns.lastIndex(where: { $0.refused && $0.user != nil }) {
            let turn = other.turns[i]
            giveBack(turn.draftText)
            draftAttachments += turn.attachments
            other.discard(turn.id)
        }
        if !other.draftText.isEmpty { giveBack(other.draftText) }
        draftAttachments += other.draftAttachments
        other.draftText = ""
        other.draftAttachments = []
    }

    /// Give up on an undelivered message.
    public func discard(_ itemID: String) {
        guard let i = turnIndex(itemID), turns[i].finished else { return }
        turns.remove(at: i)
        if failedTurn?.id == itemID {
            failedTurn = nil
            if case .failed = phase { phase = .idle }
        }
        withAnimation(.smooth) { rebuild() }
    }

    public func stop() {
        guard isBusy else { return }
        stopRequested = true
        activity = "Stopping…"
        if let runID { Task { [client = agent.client] in await client.stopRun(runID) } }
        // Mid-submit there's no run id to stop yet, and the server may already have the message:
        // let the submit finish, then stop that run.
        if !submitting { sendTask?.cancel() }
    }

    /// Stop following a reply without stopping it: its bot is being removed from this Mac.
    func abandon() {
        sendTask?.cancel()
        prompts = []
    }

    // MARK: While the agent works

    /// The agent is mid-run and takes extra guidance.
    public var canSteer: Bool { isBusy && followingRun && runID != nil && agent.server?.canSteer == true }

    /// Add what's typed to the turn in progress.
    public func steer() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSteer, let runID, !text.isEmpty, draftAttachments.isEmpty else { return }
        draftText = ""
        Task {
            do {
                try await agent.client.steer(runID, text: text)
                guard let i = turns.lastIndex(where: { !$0.finished }) else { return }
                turns[i].steers.append(ChatItem(id: UUID().uuidString, role: .user, text: text, date: .now, isLocal: true))
                withAnimation(.spring(duration: 0.4, bounce: 0.2)) { rebuild() }
            } catch {
                giveBack(text)
                showAttachmentError("\(agent.displayName) can’t take more instructions right now. Send this when the reply is done.")
            }
        }
    }

    /// Put text back in the composer, before anything typed since.
    func giveBack(_ text: String) {
        draftText = draftText.isEmpty ? text : text + "\n\n" + draftText
    }

    /// Answer a prompt: an approval choice, or what you'd say to the question ("" skips it).
    public func answer(_ prompt: RunPrompt, with value: String) {
        guard let runID, !answering.contains(prompt.id) else { return }
        answering.insert(prompt.id)
        promptError = nil
        Task {
            defer { answering.remove(prompt.id) }
            do {
                switch prompt.kind {
                case .approval: try await agent.client.respond(toApproval: prompt, runID: runID, choice: value)
                case .clarify: try await agent.client.respond(toQuestion: prompt, runID: runID, answer: value)
                }
                answered.insert(prompt.id)
                removePrompt(prompt.id)
            } catch HermesError.server(409, _, _) {
                answered.insert(prompt.id)
                removePrompt(prompt.id)
                promptError = "That was already answered, or it expired."
            } catch let e as HermesError {
                promptError = e.fullMessage
            } catch {
                promptError = error.localizedDescription
            }
        }
    }

    private func addPrompt(_ prompt: RunPrompt) {
        guard !answered.contains(prompt.id), !prompts.contains(where: { $0.id == prompt.id }) else { return }
        withAnimation(.smooth) { prompts.append(prompt) }
        app?.promptAppeared(self, prompt)
    }

    private func removePrompt(_ id: String?) {
        withAnimation(.smooth) { prompts.removeAll { id == nil || $0.id == id } }
    }

    /// Hermes lost track of a run and is holding this chat. Acknowledge that so messages flow again.
    public func continueAfterUnknownRun() async {
        do {
            try await acknowledgeUnknownRun()
            if case .failed(.runUnknown) = phase { phase = .idle }
            await sync()
        } catch let e as HermesError {
            phase = .failed(e)
        } catch {
            phase = .failed(.decoding(error.localizedDescription))
        }
    }

    private func acknowledgeUnknownRun() async throws {
        guard let lost = unresolvedRun else { return }
        do {
            try await agent.client.resolveUnknownRun(lost.status, runID: lost.id)
        } catch HermesError.server(409, _, _) {
            // Someone else acknowledged it first.
        }
        unresolvedRun = nil
        app?.runEnded(lost.id)
    }

    // MARK: Model

    /// Use `choice` in this chat from the next message on.
    public func setModel(_ choice: ModelChoice) {
        let old = model
        model = choice
        guard let id = sessionID else { return }   // applied when the chat is created
        Task {
            do {
                try await agent.client.setModel(choice, sessionID: id)
                app?.saveModel(choice, agent, sessionID: id)
            } catch {
                model = old
                showAttachmentError("Couldn’t change the model. \((error as? HermesError)?.fullMessage ?? error.localizedDescription)")
            }
        }
    }

    /// Put a message's files on the server, and their names in the message.
    private func upload(_ turnID: String, sessionID: String) async throws {
        guard let turn = turnIndex(turnID).map({ turns[$0] }) else { return }
        let files = turn.attachments.filter { $0.upload != nil }
        guard !files.isEmpty, !turn.mentioned else { return }
        defer { activity = nil }
        for a in files where turn.uploaded[a.id] == nil {
            guard let file = a.upload?.url else { continue }
            activity = "Sending \(a.name)…"
            let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            guard let size else { throw HermesError.server(status: 404, message: "“\(a.name)” is no longer there to send. Attach it again.", code: nil) }
            var attempt = 0
            while true {
                do {
                    let path = try await agent.client.upload(file, name: a.name, sessionID: sessionID)
                    if let i = turnIndex(turnID) { turns[i].uploaded[a.id] = path }
                    break
                } catch let e as HermesError where e.isTransient && e != .cancelled && attempt < (size > 5_000_000 ? 1 : 3) {
                    attempt += 1
                    try await Task.sleep(for: .seconds(attempt))
                }
                try Task.checkCancellation()
            }
            if stopRequested { throw HermesError.cancelled }
        }
        guard let i = turnIndex(turnID) else { return }
        var inlined = 0
        turns[i].message = turns[i].message.mentioning(turn.attachments.compactMap { a in
            guard let path = turns[i].uploaded[a.id] else { return nil }
            let text = a.upload?.text ?? 0
            let fits = inlined + text <= OutgoingMessage.maxInlineText
            if fits { inlined += text }
            return SentFile(name: path.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? a.name, path: path, isLongText: !fits)
        })
        turns[i].mentioned = true
        let shown = MessageContent.extract(MessageWrapper.parse(turns[i].message.text).body)
        turns[i].user?.media = turn.previews.map(MediaRef.image) + shown.media
        rebuild()
    }

    private func run(_ turnID: String, server: ServerInfo) async {
        let replyID = UUID().uuidString
        await finishTurn(turnID, replyID: replyID) {
            // Sending is a decision to carry on, and Hermes would hold this message otherwise.
            try await self.acknowledgeUnknownRun()
            let sessionID = try await self.ensureSession(server)
            if self.stopRequested { throw HermesError.cancelled }
            withAnimation(.spring(duration: 0.4, bounce: 0.2)) {
                if let i = self.turnIndex(turnID) {
                    self.turns[i].reply = ChatItem(id: replyID, role: .assistant, text: "", date: .now, isStreaming: true, isLocal: true)
                }
                self.rebuild()
            }
            try await self.upload(turnID, sessionID: sessionID)
            guard let message = self.turnIndex(turnID).map({ self.turns[$0].message }) else { throw HermesError.cancelled }
            // The API server's runs take only text; pictures need its session chat route, which accepts image parts.
            // A gateway turn always runs on the server, so there's nothing to choose.
            if server.supportsRuns, server.runsTakePictures || !message.hasImages && (self.app?.appearance.backgroundReplies ?? true) {
                let i = self.turnIndex(turnID)
                let key = i.map { self.turns[$0].key } ?? "cohort-\(UUID().uuidString)"
                let run = try await self.submit(message, sessionID: sessionID, key: key, model: i.flatMap { self.turns[$0].model })
                self.markAccepted(turnID)
                self.runID = run
                self.app?.runStarted(PendingRun(agentID: self.agent.id, sessionID: sessionID, runID: run,
                                                userText: message.text, startedAt: .now))
                if self.stopRequested {
                    await self.agent.client.stopRun(run)
                    throw HermesError.cancelled
                }
                try await self.follow(runID: run, replyID: replyID)
            } else {
                for try await event in self.agent.client.streamChat(sessionID: sessionID, message: message, server: server) {
                    self.markAccepted(turnID)
                    self.apply(event, to: replyID)
                }
                // A cancelled task just ends the stream.
                try Task.checkCancellation()
            }
        }
    }

    /// This chat's id, after creating it on the server if it's new.
    func ensureSession(_ server: ServerInfo) async throws -> String {
        if let creating { return try await creating.value }
        if let sessionID { return sessionID }
        let task = Task { () throws -> String in
            let id = server.canBrowseHistory ? try await agent.client.createSession(title: nil).id
                : "cohort_\(UUID().uuidString.prefix(12).lowercased())"
            sessionID = id
            isLoaded = true
            app?.draftBecameSession(self, id: id)
            if let model, server.canPickModel {
                try await agent.client.setModel(model, sessionID: id)
                app?.saveModel(model, agent, sessionID: id)
            }
            return id
        }
        creating = task
        defer { creating = nil }
        return try await task.value
    }

    // MARK: Command results

    func addNote(_ line: String, _ text: String = "", running: Bool = false, failed: Bool = false, sendable: Bool = false) -> String {
        var item = ChatItem(id: UUID().uuidString, role: .command, text: text, date: .now, isLocal: true)
        item.command = .init(line: line, running: running, failed: failed, sendable: sendable)
        notes.append(CommandNote(item: item, afterTurn: turns.last?.id, anchor: serverMessages.last?.id))
        withAnimation(.smooth(duration: 0.25)) { rebuild() }
        return item.id
    }

    func finishNote(_ id: String, _ text: String, failed: Bool = false) {
        guard let i = notes.firstIndex(where: { $0.item.id == id }) else { return }
        notes[i].item.text = text
        notes[i].item.command?.running = false
        notes[i].item.command?.failed = failed
        withAnimation(.smooth(duration: 0.25)) { rebuild() }
    }

    public func removeNote(_ id: String) {
        notes.removeAll { $0.item.id == id }
        withAnimation(.smooth(duration: 0.25)) { rebuild() }
    }

    /// The transcript without what was taken back. In a chat that was compacted Hermes keeps listing the
    /// older copies of those messages, which have lower row ids than the one that was removed.
    var shownMessages: [HermesMessage] {
        guard let sessionID, let app else { return serverMessages }
        let cuts = app.takenBack(agent, sessionID: sessionID)
        guard !cuts.isEmpty else { return serverMessages }
        return serverMessages.filter { m in
            guard let id = Double(m.id), let at = m.timestamp?.date.timeIntervalSince1970 else { return true }
            return !cuts.contains { $0.count == 2 && id < $0[0] && at >= $0[1] }
        }
    }

    /// Take back `row` and what followed it, on the server and here.
    func takeBack(_ row: HermesMessage) async throws {
        guard let sessionID else { return }
        try await agent.client.undo(sessionID: sessionID, row: row.id)
        if let id = Double(row.id), let at = row.timestamp?.date.timeIntervalSince1970,
           serverMessages.contains(where: { $0.id != row.id && Self.isCopy($0, of: row) }) || hasSummary {
            app?.remember(takenBack: [id, at], agent, sessionID: sessionID)
        }
        await reread()
    }

    /// This chat was compacted.
    private var hasSummary: Bool {
        serverMessages.contains { $0.text.hasPrefix("[CONTEXT COMPACTION") || $0.text.hasPrefix("[PRIOR CONTEXT") }
    }

    /// Read the chat again after something other than a message changed it.
    func reread() async {
        turns.removeAll { $0.finished && $0.accepted }
        isLoaded = false
        await loadIfNeeded()
    }

    private func markAccepted(_ turnID: String) {
        guard let i = turnIndex(turnID), !turns[i].accepted else { return }
        turns[i].accepted = true
        // The server has them now.
        for a in turns[i].attachments { a.discard() }
    }

    /// Submit a run; a dropped connection retries with the same idempotency key, so it can't start twice.
    private func submit(_ message: OutgoingMessage, sessionID: String, key: String, model: ModelChoice?) async throws -> String {
        submitting = true
        defer { submitting = false }
        var attempt = 0
        while true {
            do {
                let status = try await agent.client.submitRun(sessionID: sessionID, message: message, idempotencyKey: key, model: model)
                guard let id = status.run_id else { throw HermesError.decoding("The server didn’t return a run id.") }
                return id
            } catch let e as HermesError where e.isTransient && attempt < 3 {
                attempt += 1
                try await Task.sleep(for: .seconds(attempt))
            }
        }
    }

    /// Stream a run's events into the reply. If the stream drops, check on the run and pick the
    /// stream up again from the last event seen, until the run finishes.
    private func follow(runID: String, replyID: String) async throws {
        followingRun = true
        // Some servers only list a question on the run itself, not in its events.
        let poller = agent.server?.canResolveUnknownRuns != true ? nil : Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.promptPollInterval)
                guard !Task.isCancelled, let status = try? await agent.client.runStatus(runID), !Task.isCancelled else { continue }
                showPrompts(of: status)
            }
        }
        defer {
            poller?.cancel()
            followingRun = false
            prompts = []
        }
        var lastSeq = -1
        var failures = 0
        var missing = 0
        while true {
            do {
                for try await event in agent.client.runEvents(runID, after: lastSeq) {
                    if case .checkpoint(let seq) = event { lastSeq = seq; failures = 0; continue }
                    apply(event, to: replyID)
                    if event == .completed { return }
                }
            } catch let e as HermesError {
                switch e {
                // The run's own ending, as told by its events.
                case .runFailed, .interrupted, .cancelled: throw e
                default: break   // the connection's problem: ask about the run instead
                }
            }
            try Task.checkCancellation()
            // The stream closed without the run finishing. Ask the server where the run is.
            do {
                let status = try await agent.client.runStatus(runID)
                missing = 0
                if failures > 0 { activity = nil }
                failures = 0
                if try isDone(status, runID: runID, replyID: replyID) { return }
                showPrompts(of: status)
            } catch HermesError.runLost {
                // Once could be a server still starting up. Twice, and it isn't coming back.
                missing += 1
                if missing >= 2 { throw HermesError.runLost }
            } catch let e as HermesError where e.isTransient {
                failures += 1
                activity = "Reconnecting…"
            }
            try await Task.sleep(for: .seconds(min(30, 1 << min(failures, 5))))
        }
    }

    private func showPrompts(of status: HermesClient.RunStatus) {
        guard let pending = status.pending_controls else { return }
        for gone in prompts where !pending.contains(where: { $0.id == gone.id }) && !answering.contains(gone.id) { removePrompt(gone.id) }
        for prompt in pending { addPrompt(prompt) }
    }

    /// Has the run ended well? Throws how it ended if not.
    private func isDone(_ status: HermesClient.RunStatus, runID: String, replyID: String) throws -> Bool {
        if status.isActive { return false }
        if status.isUnknown {
            unresolvedRun = (runID, status)
            throw HermesError.runUnknown
        }
        if let steer = status.pending_steer, !steer.isEmpty { apply(.undeliveredSteer(steer), to: replyID) }
        switch status.status {
        case "completed":
            if let output = status.output { apply(.final(output), to: replyID) }
            return true
        case "interrupted": throw HermesError.interrupted(status.error)
        case "cancelled": throw stopRequested ? HermesError.cancelled : HermesError.runFailed("The run was stopped on the server.")
        default: throw HermesError.runFailed(status.error ?? "The run \(status.status) on the server.")
        }
    }

    /// Shared ending for a turn, however it was started: settle the reply, then let the app
    /// refresh previews and forget the run.
    private func finishTurn(_ turnID: String, replyID: String, _ body: () async throws -> Void) async {
        app?.turnStarted(self)
        var failure: HermesError?
        do {
            try await body()
        } catch let e as HermesError {
            failure = e
        } catch is CancellationError {
            failure = .cancelled
        } catch {
            failure = .decoding(error.localizedDescription)
        }
        finishReply(replyID, turnID: turnID)
        if failure == .readOnlyChat { refusedByServer = true }
        if let i = turnIndex(turnID) {
            turns[i].finished = true
            // Streamed chats open the stream first and refuse inside it.
            if failure == .readOnlyChat { turns[i].accepted = false }
            if let failure, !turns[i].accepted {
                // A clear answer from the server means it isn't there; a dropped connection means it might be.
                turns[i].refused = !failure.isTransient && failure != .cancelled
                turns[i].user?.failure = failure
            }
            if failure != nil, failure != .cancelled { failedTurn = turns[i] }
        }
        phase = failure.flatMap { $0 == .cancelled ? nil : .failed($0) } ?? .idle
        activity = nil
        prompts = []
        // Keep a run we only lost touch with, so the next connection or launch can ask about it again.
        let keepRun: Bool = switch failure { case .runUnknown, .unauthorized, .signInExpired: true; default: false }
        if let runID, !keepRun { app?.runEnded(runID) }
        if let runID, keepRun { app?.runParked(runID) }
        runID = nil
        rebuild()
        await app?.turnFinished(self, replied: failure == nil)
    }

    private func apply(_ event: ChatStreamEvent, to replyID: String) {
        guard let i = items.lastIndex(where: { $0.id == replyID }) else { return }
        switch event {
        case .started(let id): runID = id
        case .delta(let d):
            setStreamText((streamRaw[replyID] ?? "") + d, at: i, id: replyID)
            activity = nil
        case .commentary(let c):
            let raw = streamRaw[replyID] ?? ""
            setStreamText(raw + (raw.isEmpty ? "" : "\n\n") + c, at: i, id: replyID)
        case .final(let content):
            captureMedia(streamed: streamRaw[replyID] ?? "", final: content)
            if (streamRaw[replyID] ?? "").isEmpty || gaps.contains(replyID) { setStreamText(content, at: i, id: replyID) }
        case .reasoning: activity = "Thinking…"
        case .toolStarted(let name, let preview):
            items[i].tools.append(.init(id: UUID().uuidString, name: name, running: true, arguments: preview))
            activity = "Using \(Self.toolLabel(name))…"
        case .toolFinished(let name, let failed):
            if let t = items[i].tools.lastIndex(where: { $0.name == name && $0.running }) {
                items[i].tools[t].running = false
                items[i].tools[t].failed = failed
            }
            activity = "Thinking…"
        case .prompt(let prompt): addPrompt(prompt)
        case .promptSettled(let id): removePrompt(id)
        case .truncated: gaps.insert(replyID)
        case .queued(let message): activity = message.isEmpty ? "Hermes is restarting. Your message is saved." : message
        case .undeliveredSteer(let text):
            if let t = turns.firstIndex(where: { $0.reply?.id == replyID }) { turns[t].steers.removeAll { text.contains($0.text) } }
            giveBack(text)
        case .checkpoint, .completed: break
        }
    }

    private func setStreamText(_ raw: String, at i: Int, id: String) {
        streamRaw[id] = raw
        guard raw.contains("MEDIA:") || raw.contains("![") || raw.contains("http") || raw.contains("[") else {
            items[i].text = raw
            return
        }
        let content = MessageContent.extract(raw)
        items[i].text = content.text
        if items[i].media != content.media { items[i].media = content.media }
    }

    /// A live reply's final text carries the agent's image attachments inline (Hermes swaps each
    /// readable `MEDIA:` tag for a `data:` image). Keep those bytes, keyed by the tag's path, so the
    /// stored transcript, which only has the path, can still show them later.
    private func captureMedia(streamed: String, final: String) {
        let paths = MessageContent.mediaTagPaths(in: streamed)
        guard !paths.isEmpty, final.contains("data:image/"), let app else { return }
        let resolved = MessageContent.resolvedMedia(in: final)
        guard resolved.count == paths.count else { return }
        let host = agent.account.endpoint.displayHost
        for (path, hit) in zip(paths, resolved) {
            if let data = hit.data { app.media.capture(data, mime: hit.mime, path: path, host: host) }
        }
    }

    private func finishReply(_ replyID: String, turnID: String) {
        streamRaw[replyID] = nil
        gaps.remove(replyID)
        guard let i = items.lastIndex(where: { $0.id == replyID }) else { return }
        items[i].isStreaming = false
        for t in items[i].tools.indices { items[i].tools[t].running = false }
        let turn = turnIndex(turnID)
        if items[i].text.isEmpty && items[i].tools.isEmpty && items[i].media.isEmpty {
            items.remove(at: i)
            if let turn { turns[turn].reply = nil }
        } else if let turn {
            turns[turn].reply = items[i]
        }
    }

    static func toolLabel(_ raw: String) -> String {
        let spaced = raw.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: ".", with: " ")
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }
}
