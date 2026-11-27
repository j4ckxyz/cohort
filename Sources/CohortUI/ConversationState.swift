import Foundation
import HermesKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

public struct ChatItem: Identifiable, Equatable {
    /// `.event` rows are small centred lines (model changed, background work finished…).
    public enum Role: Equatable { case user, assistant, event }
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
    @ObservationIgnored private var serverMessages: [HermesMessage] = []
    @ObservationIgnored private var sendTask: Task<Void, Never>?
    @ObservationIgnored private var syncing = false
    @ObservationIgnored private var runID: String?
    @ObservationIgnored private weak var app: AppModel?
    /// What the agent has streamed so far, before media is pulled out of it.
    @ObservationIgnored private var streamRaw: [String: String] = [:]
    /// What the last send held, so Retry can put attachments back as well as text.
    @ObservationIgnored private var lastSent: (text: String, attachments: [ComposerAttachment])?
    @ObservationIgnored private var errorClearTask: Task<Void, Never>?

    static let pageSize = 200

    init(agent: AgentState, sessionID: String?, app: AppModel) {
        self.agent = agent
        self.sessionID = sessionID
        self.app = app
    }

    public var isBusy: Bool { phase == .sending }
    public var session: HermesSession? { agent.allSessions.first { $0.id == sessionID } }
    public var title: String {
        if let t = session?.title, !t.isEmpty { return t }
        guard sessionID != nil else { return "New Chat" }
        guard let first = items.first(where: { $0.role == .user }) else { return "Chat" }
        if !first.text.isEmpty { return String(first.text.prefix(40)) }
        if case .attachedFile(let name, _)? = first.media.first(where: { if case .attachedFile = $0 { true } else { false } }) { return name }
        return first.media.isEmpty ? "Chat" : "Photo"
    }

    public func loadIfNeeded() async {
        guard !isLoaded, phase != .loading else { return }
        guard let id = sessionID, agent.server?.canBrowseHistory == true else { isLoaded = true; return }
        phase = .loading
        do {
            let page = try await agent.client.messages(sessionID: id, limit: Self.pageSize)
            serverMessages = page.messages
            hasEarlier = page.hasEarlier
            items = Self.items(from: serverMessages)
            isLoaded = true
            phase = .idle
            app?.markSeen(agent, sessionID: id)
        } catch let e as HermesError {
            phase = .failed(e)
        } catch {
            phase = .failed(.decoding(error.localizedDescription))
        }
    }

    /// A chat Cohort just created: nothing on the server to load yet.
    func markLoaded() { isLoaded = true }

    public func reload() async {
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
        serverMessages = page.messages.filter { !known.contains($0.id) } + serverMessages
        hasEarlier = page.hasEarlier
        items = Self.items(from: serverMessages)
    }

    /// Pull in messages that arrived from elsewhere (Discord, a cron delivery, another device).
    /// New messages animate in; replacing our own optimistic bubbles does not.
    func sync() async {
        guard isLoaded, !isBusy, !syncing, let id = sessionID else { return }
        syncing = true
        defer { syncing = false }
        guard let page = try? await agent.client.messages(sessionID: id, limit: 100), !isBusy else { return }
        let known = Set(serverMessages.map(\.id))
        let fresh = page.messages.filter { !known.contains($0.id) }
        let hadLocal = items.contains(where: \.isLocal)
        guard !fresh.isEmpty || hadLocal else { return }
        serverMessages.append(contentsOf: fresh)
        let rebuilt = Self.items(from: serverMessages)
        if hadLocal {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { items = rebuilt }
        } else {
            withAnimation(.spring(duration: 0.45, bounce: 0.25)) { items = rebuilt }
        }
    }

    // MARK: Transcript → bubbles

    /// Fold raw rows into bubbles: tool calls (with their results) collapse onto the next reply,
    /// cron deliveries move to the agent's side, reply framing becomes a quote.
    static func items(from messages: [HermesMessage]) -> [ChatItem] {
        var out: [ChatItem] = []
        var pending: [ChatItem.ToolActivity] = []
        for m in messages {
            if m.display_kind == "hidden" { continue }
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
            let wrapper = m.role == "user" ? MessageWrapper.parse(m.text) : MessageWrapper(kind: .plain, body: m.text)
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
        agent.server != nil && attachmentsLoading == 0
            && (!draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !draftAttachments.isEmpty)
    }

    public func send() {
        guard canSend, !isBusy else { return }
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let attachments = draftAttachments
        draftText = ""
        draftAttachments = []
        attachmentError = nil
        lastSent = (text, attachments)
        send(Self.compose(text, attachments), previews: attachments.compactMap {
            if case .image(_, let file, _) = $0.payload { file } else { nil }
        })
    }

    /// Send `text` as the next turn. Where the server supports runs, the turn runs on the server
    /// independently of Cohort: switching chats, dropping the connection or quitting doesn't stop it.
    public func send(_ text: String) {
        lastSent = nil
        send(OutgoingMessage(text: text), previews: [])
    }

    /// `previews` are the attached pictures on disk, shown in the bubble until the server has the turn.
    func send(_ message: OutgoingMessage, previews: [URL]) {
        guard !isBusy, let server = agent.server, !message.isEmpty else { return }
        var item = ChatItem(id: UUID().uuidString, role: .user, text: "", date: .now, isLocal: true)
        let content = MessageContent.extract(message.text)
        item.text = content.text
        item.media = previews.map(MediaRef.image) + content.media
        withAnimation(.spring(duration: 0.4, bounce: 0.2)) { items.append(item) }
        phase = .sending
        sendTask = Task { await run(message: message, server: server) }
    }

    /// Documents first (models answer long-context questions better with the question last), then
    /// what was typed. Pictures go as separate parts.
    static func compose(_ text: String, _ attachments: [ComposerAttachment]) -> OutgoingMessage {
        var blocks: [String] = []
        var images: [String] = []
        for a in attachments {
            switch a.payload {
            case .image(let url, _, _): images.append(url)
            case .document(let body, let note): blocks.append(OutgoingMessage.attachedFileBlock(name: a.name, body: body, note: note))
            }
        }
        if !text.isEmpty { blocks.append(text) }
        return OutgoingMessage(text: blocks.joined(separator: "\n\n"), imageDataURLs: images)
    }

    // MARK: Attachments

    static let maxImages = 10

    /// Characters of text a new document may still use.
    var textBudget: Int {
        OutgoingMessage.maxTextLength - 4_000 - draftAttachments.reduce(0) { $0 + $1.textLength }
    }

    public func attach(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        attachmentsLoading += urls.count
        Task {
            for url in urls {
                let budget = textBudget
                let result = await Task.detached(priority: .userInitiated) {
                    Result { try AttachmentLoader.load(url: url, textBudget: budget) }
                }.value
                attachmentsLoading -= 1
                accept(result, name: url.lastPathComponent)
            }
        }
    }

    public func attach(imageData data: Data, name: String) {
        attachmentsLoading += 1
        Task {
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
            let total = draftAttachments.reduce(attachment.requestBytes) { $0 + $1.requestBytes } + draftText.utf8.count
            if total > OutgoingMessage.maxRequestBytes {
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
    func resume(_ pending: PendingRun) {
        guard !isBusy else { return }
        sendTask = Task {
            await loadIfNeeded()
            guard !isBusy else { return }
            phase = .sending
            // Finished while Cohort was closed: the reply is already in the transcript.
            if let status = try? await agent.client.runStatus(pending.runID), status.isActive {
            } else {
                phase = .idle
                app?.runEnded(pending.runID)
                if let app { await app.turnFinished(self) }
                return
            }
            let shown = MessageContent.extract(pending.userText)
            if !items.contains(where: { $0.role == .user && $0.text == shown.text }) {
                var item = ChatItem(id: UUID().uuidString, role: .user, text: shown.text, date: pending.startedAt, isLocal: true)
                item.media = shown.media
                items.append(item)
            }
            let replyID = UUID().uuidString
            items.append(ChatItem(id: replyID, role: .assistant, text: "", date: .now, isStreaming: true, isLocal: true))
            runID = pending.runID
            await finishTurn(replyID: replyID) {
                try await self.follow(runID: pending.runID, replyID: replyID)
            }
        }
    }

    public func retry() {
        guard case .failed = phase, let last = items.last(where: { $0.role == .user }) else { return }
        if items.last?.role == .assistant, items.last?.text.isEmpty == true { items.removeLast() }
        items.removeAll { $0.id == last.id }
        draftText = lastSent?.text ?? last.text
        draftAttachments = lastSent?.attachments ?? []
        phase = .idle
        send()
    }

    public func stop() {
        sendTask?.cancel()
        if let runID { Task { [client = agent.client] in await client.stopRun(runID) } }
    }

    private func run(message: OutgoingMessage, server: ServerInfo) async {
        let replyID = UUID().uuidString
        await finishTurn(replyID: replyID) {
            if self.sessionID == nil {
                if server.canBrowseHistory {
                    let created = try await self.agent.client.createSession(title: nil)
                    self.sessionID = created.id
                } else {
                    self.sessionID = "cohort_\(UUID().uuidString.prefix(12).lowercased())"
                }
                self.isLoaded = true
                self.app?.draftBecameSession(self, id: self.sessionID!)
            }
            let sessionID = self.sessionID!
            withAnimation(.spring(duration: 0.4, bounce: 0.2)) {
                self.items.append(ChatItem(id: replyID, role: .assistant, text: "", date: .now, isStreaming: true, isLocal: true))
            }
            // /v1/runs takes a plain string; pictures need the session chat route, which accepts image parts.
            if server.supportsRuns, !message.hasImages, self.app?.appearance.backgroundReplies ?? true {
                let run = try await self.submit(message.text, sessionID: sessionID)
                self.runID = run
                self.app?.runStarted(PendingRun(agentID: self.agent.id, sessionID: sessionID, runID: run,
                                                userText: message.text, startedAt: .now))
                try await self.follow(runID: run, replyID: replyID)
            } else {
                for try await event in self.agent.client.streamChat(sessionID: sessionID, message: message, server: server) {
                    self.apply(event, to: replyID)
                }
            }
        }
    }

    /// Submit a run; a dropped connection retries with the same idempotency key, so it can't start twice.
    private func submit(_ text: String, sessionID: String) async throws -> String {
        let key = "cohort-\(UUID().uuidString)"
        var attempt = 0
        while true {
            do {
                let status = try await agent.client.submitRun(sessionID: sessionID, message: text, idempotencyKey: key)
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
        var lastSeq = -1
        var failures = 0
        while true {
            var streamError: Error?
            do {
                for try await event in agent.client.runEvents(runID, after: lastSeq) {
                    if case .checkpoint(let seq) = event { lastSeq = seq; failures = 0; continue }
                    apply(event, to: replyID)
                    if event == .completed { return }
                }
            } catch let e as HermesError {
                if case .runFailed = e { throw e }
                if case .cancelled = e { throw e }
                streamError = e
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                streamError = error
            }
            try Task.checkCancellation()
            // The stream closed without the run finishing. Ask the server where the run is.
            if let status = try? await agent.client.runStatus(runID) {
                if !status.isActive {
                    if status.status == "completed" {
                        if (streamRaw[replyID] ?? "").isEmpty, let output = status.output { apply(.final(output), to: replyID) }
                        return
                    }
                    throw HermesError.runFailed(status.error ?? "The run \(status.status) on the server.")
                }
                if streamError == nil { failures = 0 }
            } else {
                failures += 1
                activity = "Reconnecting…"
            }
            try await Task.sleep(for: .seconds(min(30, 1 << min(failures, 5))))
        }
    }

    /// Shared ending for a turn, however it was started: settle the reply, then let the app
    /// refresh previews and forget the run.
    private func finishTurn(replyID: String, _ body: () async throws -> Void) async {
        app?.turnStarted(self)
        do {
            try await body()
            finishReply(replyID)
            phase = .idle
        } catch HermesError.cancelled {
            finishReply(replyID)
            phase = .idle
        } catch is CancellationError {
            finishReply(replyID)
            phase = .idle
        } catch let e as HermesError {
            finishReply(replyID)
            phase = .failed(e)
        } catch {
            finishReply(replyID)
            phase = .failed(.decoding(error.localizedDescription))
        }
        activity = nil
        if let runID { app?.runEnded(runID) }
        runID = nil
        if let app { await app.turnFinished(self) }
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
            if (streamRaw[replyID] ?? "").isEmpty { setStreamText(content, at: i, id: replyID) }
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
        case .approvalRequested(let what):
            activity = "Waiting for approval on the server: \(what)"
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

    private func finishReply(_ replyID: String) {
        streamRaw[replyID] = nil
        guard let i = items.lastIndex(where: { $0.id == replyID }) else { return }
        items[i].isStreaming = false
        for t in items[i].tools.indices { items[i].tools[t].running = false }
        if items[i].text.isEmpty && items[i].tools.isEmpty { items.remove(at: i) }
    }

    static func toolLabel(_ raw: String) -> String {
        let spaced = raw.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: ".", with: " ")
        return spaced.prefix(1).uppercased() + spaced.dropFirst()
    }
}
