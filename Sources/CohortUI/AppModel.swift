import AppKit
import Foundation
import HermesKit
import Observation
import SwiftUI

public enum SidebarItem: Hashable, Codable, Sendable {
    /// The agent itself — shows its open draft or most recent conversation.
    case agent(UUID)
    case session(agent: UUID, id: String)
    /// The agent's routines (cron jobs) — the grid, or one routine's runs when `job` is set.
    case routines(agent: UUID, job: String?)

    var agentID: UUID {
        switch self { case .agent(let a), .session(let a, _), .routines(let a, _): a }
    }
}

public enum ConnectionState: Equatable {
    case idle, connecting, connected, failed(HermesError)

    var error: HermesError? { if case .failed(let e) = self { e } else { nil } }
}

/// Live state for one agent (a Hermes profile).
@Observable
public final class AgentState: Identifiable {
    public let id: UUID
    public var account: AgentAccount
    public private(set) var client: HermesClient
    public var connection: ConnectionState = .idle
    public var server: ServerInfo?
    /// Every session the server returned (including cron/sub-agent/empty).
    public var allSessions: [HermesSession] = []
    public var jobs: [HermesJob] = []
    public var jobsError: HermesError?
    public var customAvatar: NSImage?
    /// A new chat that has not been sent yet (or is mid-first-turn).
    var draft: ConversationState?
    /// Sources that returned conversations last time; nil until the first full probe.
    var activeSources: Set<String>?

    init(account: AgentAccount, apiKey: String) {
        self.id = account.id
        self.account = account
        self.client = HermesClient(endpoint: account.endpoint, apiKey: apiKey)
    }

    func updateKey(_ key: String) {
        client = HermesClient(endpoint: account.endpoint, apiKey: key)
    }

    public var displayName: String {
        if let n = account.customName, !n.isEmpty { return n }
        let raw = account.endpoint.profile ?? (server?.agentModelName == "hermes-agent" ? nil : server?.agentModelName) ?? "Hermes"
        return Self.prettify(raw)
    }

    static func prettify(_ raw: String) -> String {
        raw.split(whereSeparator: { $0 == "-" || $0 == "_" }).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// Conversations with a person — cron runs, sub-agents and empty shells removed.
    public var conversations: [HermesSession] {
        allSessions.filter(SessionClassifier.isUserFacing)
            .sorted { ($0.activityDate ?? .distantPast) > ($1.activityDate ?? .distantPast) }
    }

    public var automatedSessions: [HermesSession] {
        allSessions.filter { SessionClassifier.kind(of: $0) != .conversation }
    }

    public var latest: HermesSession? { conversations.first }

    /// A profile Cohort found on the server but can't open yet: Hermes profiles each check their
    /// own API_SERVER_KEY, and new profiles have none until one is written to their .env.
    public var needsKey: Bool {
        if case .failed(.unauthorized(profileScoped: true)) = connection { return true }
        return false
    }

    /// The bot's colour as Hermes defines it for this profile.
    public var tint: Color { AgentAvatar.hermesColor(profile: account.endpoint.profile) }

    /// Routines in the order people care about: active ones by next run, then paused/finished.
    public var sortedJobs: [HermesJob] {
        jobs.sorted { a, b in
            if a.isPaused != b.isPaused { return !a.isPaused }
            let na = a.next_run_at?.date ?? .distantFuture, nb = b.next_run_at?.date ?? .distantFuture
            if na != nb { return na < nb }
            return a.displayName.localizedStandardCompare(b.displayName) == .orderedAscending
        }
    }
}

@Observable
public final class AppModel {
    public var agents: [AgentState] = []
    public var selection: SidebarItem?
    public var searchText = ""
    public var showInspector = true
    public var presentingAddAgent = false
    public var presentingHelp = false
    /// App updates (Sparkle in the shipping app; nil in previews and the snapshot tool).
    public var updater: (any SoftwareUpdater)?
    public var presentingNewBot = false
    /// Agents whose chats are listed under them in the sidebar.
    public var expandedAgents: Set<UUID> = []
    public let appearance: AppearanceSettings
    public let favicons = FaviconStore()
    public let media: MediaStore
    /// Show cron / sub-agent sessions in the sidebar too (off by default).
    public var showAutomatedRuns: Bool {
        didSet { defaults.set(showAutomatedRuns, forKey: "showAutomatedRuns") }
    }

    @ObservationIgnored let store: AccountStore
    @ObservationIgnored let secrets: SecretStore
    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored private var conversations: [String: ConversationState] = [:]
    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    /// Last activity timestamp the user has seen, per session — drives the unread dot.
    /// Observed so unread dots update the moment a chat is opened.
    private var seen: [String: Double]
    /// Per agent: when Cohort first loaded its chats. Anything older counts as read.
    @ObservationIgnored private var baselines: [String: Double]
    /// Hosts whose profile roster was already looked up this launch.
    @ObservationIgnored private var discoveredHosts: Set<String> = []
    /// "<base url>|<profile>" the user removed, so discovery doesn't bring them back.
    @ObservationIgnored private var dismissedProfiles: Set<String>
    /// Turns in progress, by conversation: drives the working avatar and the sidebar's "typing" line.
    private var workingTurns: [ObjectIdentifier: WorkingTurn] = [:]
    /// Chats where the agent is mid-reply for someone else (Discord, another app, an earlier launch),
    /// by "<agent>/<session>", with when that was last seen.
    private var remoteWork: [String: Date] = [:]
    /// Server-side runs Cohort is following; saved so a relaunch picks them up again.
    @ObservationIgnored private var pendingRuns: [PendingRun]
    /// Bots being set up on a server. They show in the sidebar until they come online.
    public private(set) var pendingBots: [PendingBot]

    struct WorkingTurn: Equatable { var agentID: UUID; var sessionID: String? }

    public init(store: AccountStore, secrets: SecretStore, defaults: UserDefaults = .standard) {
        self.store = store
        self.secrets = secrets
        self.defaults = defaults
        self.showAutomatedRuns = defaults.bool(forKey: "showAutomatedRuns")
        self.seen = (defaults.dictionary(forKey: "seenActivity") as? [String: Double]) ?? [:]
        self.baselines = (defaults.dictionary(forKey: "unreadBaselines") as? [String: Double]) ?? [:]
        self.dismissedProfiles = Set(defaults.stringArray(forKey: "dismissedProfiles") ?? [])
        self.pendingRuns = Self.decode([PendingRun].self, defaults.data(forKey: "pendingRuns"))
            .filter { Date().timeIntervalSince($0.startedAt) < 86_400 }
        self.pendingBots = Self.decode([PendingBot].self, defaults.data(forKey: "pendingBots"))
        self.appearance = AppearanceSettings(defaults: defaults, directory: store.directory)
        self.media = MediaStore(capturedDirectory: store.directory)
        for account in store.loadAccounts() {
            let agent = AgentState(account: account, apiKey: secrets.key(for: account.id) ?? "")
            agent.customAvatar = loadAvatar(account.id)
            agents.append(agent)
        }
    }

    #if COHORT_DEV_SEED
    /// Testing builds only (`COHORT_DEV_SEED=1 Scripts/build-app.sh`): if there are no agents and a
    /// one-time `cohort-seed.json` ({"server", "apiKey", "profile"?}) sits in the sandbox temp dir,
    /// run exactly what the setup page's Connect button runs, then delete the file.
    public func seedFromDevFileIfNeeded() async {
        let url = FileManager.default.temporaryDirectory.appending(path: "cohort-seed.json")
        guard let data = try? Data(contentsOf: url) else { return }
        try? FileManager.default.removeItem(at: url)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
              let server = obj["server"], let key = obj["apiKey"] else { return }
        guard agents.isEmpty else {
            // Agents already set up but their keys couldn't be read: give that server's agents the key.
            let base = (try? HermesEndpoint.parse(server, profile: nil))?.baseURL
            for agent in agents where agent.account.endpoint.baseURL == base && (secrets.key(for: agent.id) ?? "").isEmpty {
                secrets.setKey(key, for: agent.id)
                agent.updateKey(key)
            }
            return
        }
        _ = try? await addAgent(address: server, profile: obj["profile"], apiKey: key)
    }
    #endif

    private static func decode<T: Decodable & RangeReplaceableCollection>(_ type: T.Type, _ data: Data?) -> T {
        data.flatMap { try? JSONDecoder().decode(T.self, from: $0) } ?? T()
    }

    public static func live() -> AppModel {
        let store = AccountStore.applicationSupport()
        return AppModel(store: store, secrets: SecretStorage.live(directory: store.directory))
    }

    // MARK: Agents

    public var pinnedAgents: [AgentState] { filtered(agents.filter(\.account.pinned)) }
    public var otherAgents: [AgentState] {
        filtered(agents.filter { !$0.account.pinned })
            .sorted {
                // Bots waiting for a key sink below the ones you can talk to.
                if $0.needsKey != $1.needsKey { return !$0.needsKey }
                return ($0.latest?.activityDate ?? $0.account.addedAt) > ($1.latest?.activityDate ?? $1.account.addedAt)
            }
    }

    private func filtered(_ list: [AgentState]) -> [AgentState] {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return list }
        return list.filter { a in
            a.displayName.localizedCaseInsensitiveContains(q)
                || a.conversations.contains { ($0.title ?? "").localizedCaseInsensitiveContains(q) || ($0.preview ?? "").localizedCaseInsensitiveContains(q) }
        }
    }

    public func agent(_ id: UUID?) -> AgentState? { agents.first { $0.id == id } }

    /// Validate credentials against the server and add the agent. Throws a presentable error.
    public func addAgent(address: String, profile: String?, apiKey: String) async throws -> AgentState {
        let endpoint = try HermesEndpoint.parse(address, profile: profile)
        if let existing = agents.first(where: { $0.account.endpoint == endpoint }) {
            // Already listed (e.g. discovered and waiting for a key): just try the new key on it.
            guard existing.connection.error != nil else {
                throw HermesError.server(status: 409, message: "This agent is already added.", code: nil)
            }
            _ = try await HermesClient(endpoint: endpoint, apiKey: apiKey).negotiate()
            await updateKey(existing, key: apiKey)
            selection = .agent(existing.id)
            return existing
        }
        dismissedProfiles.remove(dismissKey(endpoint))
        let client = HermesClient(endpoint: endpoint, apiKey: apiKey)
        let info = try await client.negotiate()
        let account = AgentAccount(endpoint: endpoint)
        secrets.setKey(apiKey, for: account.id)
        let agent = AgentState(account: account, apiKey: apiKey)
        agent.server = info
        agent.connection = .connected
        agents.append(agent)
        persist()
        await refresh(agent)
        selection = .agent(agent.id)
        await discoverSiblings(of: agent)
        return agent
    }

    // MARK: Profile discovery

    private func dismissKey(_ e: HermesEndpoint) -> String { "\(e.baseURL.absoluteString)|\(e.profile ?? "default")" }

    /// Add every other profile served by `agent`'s host (once per launch). Each first tries the
    /// key we already hold — profiles that share the same key string accept it — and otherwise
    /// appears as "needs API key" rather than being invisible.
    func discoverSiblings(of agent: AgentState) async {
        let base = agent.account.endpoint.baseURL
        guard !discoveredHosts.contains(base.absoluteString) else { return }
        discoveredHosts.insert(base.absoluteString)
        guard let names = await ProfileDiscovery.discover(near: agent.account.endpoint) else { return }
        let donorKey = secrets.key(for: agent.id) ?? ""
        for name in names {
            let endpoint = HermesEndpoint(baseURL: base, profile: name)
            guard !agents.contains(where: { $0.account.endpoint == endpoint }),
                  !dismissedProfiles.contains(dismissKey(endpoint)) else { continue }
            let shared = (try? await HermesClient(endpoint: endpoint, apiKey: donorKey).negotiate()) != nil
            let found = addAgentUnverified(endpoint: endpoint, apiKey: shared ? donorKey : "")
            await connect(found)
        }
    }

    /// Add an agent without contacting the server first (it connects in the background and
    /// shows any connection error in place). Used by tooling and for importing saved setups.
    @discardableResult
    public func addAgentUnverified(endpoint: HermesEndpoint, apiKey: String, name: String? = nil, pinned: Bool = false) -> AgentState {
        let account = AgentAccount(endpoint: endpoint, customName: name, pinned: pinned)
        secrets.setKey(apiKey, for: account.id)
        let agent = AgentState(account: account, apiKey: apiKey)
        agents.append(agent)
        persist()
        return agent
    }

    public func removeAgent(_ agent: AgentState) {
        dismissedProfiles.insert(dismissKey(agent.account.endpoint))
        defaults.set(Array(dismissedProfiles), forKey: "dismissedProfiles")
        secrets.removeKey(for: agent.id)
        if let url = store.avatarURL(for: agent.id) { try? FileManager.default.removeItem(at: url) }
        agents.removeAll { $0.id == agent.id }
        if selection?.agentID == agent.id { selection = agents.first.map { .agent($0.id) } }
        persist()
    }

    public func togglePin(_ agent: AgentState) {
        agent.account.pinned.toggle()
        persist()
    }

    public func rename(_ agent: AgentState, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        agent.account.customName = trimmed.isEmpty ? nil : trimmed
        persist()
    }

    public func updateKey(_ agent: AgentState, key: String) async {
        secrets.setKey(key, for: agent.id)
        agent.updateKey(key)
        await connect(agent)
    }

    public func setAvatar(_ agent: AgentState, from url: URL?) {
        guard let dest = store.avatarURL(for: agent.id) else { return }
        guard let url, let image = NSImage(contentsOf: url) else {
            try? FileManager.default.removeItem(at: dest)
            agent.customAvatar = nil
            return
        }
        let resized = image.squareThumbnail(256)
        if let tiff = resized.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: dest)
        }
        agent.customAvatar = resized
    }

    private func loadAvatar(_ id: UUID) -> NSImage? {
        store.avatarURL(for: id).flatMap { NSImage(contentsOf: $0) }
    }

    func persist() { store.saveAccounts(agents.map(\.account)) }

    // MARK: Loading

    public func connectAll() async {
        await withTaskGroup(of: Void.self) { group in
            for agent in agents { group.addTask { await self.connect(agent) } }
        }
    }

    public func connect(_ agent: AgentState) async {
        agent.connection = .connecting
        do {
            agent.server = try await agent.client.negotiate()
            agent.activeSources = nil
            agent.connection = .connected
            await refresh(agent)
            if refreshTask != nil { scanSourcesIfNeeded(agent) }
            await discoverSiblings(of: agent)
        } catch let e as HermesError {
            agent.connection = .failed(e)
        } catch {
            agent.connection = .failed(.decoding(error.localizedDescription))
        }
    }

    public func refresh(_ agent: AgentState) async {
        guard let server = agent.server else { return }
        if server.canBrowseHistory {
            do {
                // Full probe of every known platform on first load, then only the ones in use.
                let probe = (agent.activeSources ?? HermesClient.conversationalSources).union(knownSources(agent))
                let result = try await agent.client.listConversations(probing: probe)
                agent.allSessions = result.sessions
                agent.activeSources = result.activeSources
                if baselines[agent.id.uuidString] == nil {
                    baselines[agent.id.uuidString] = Date().timeIntervalSince1970
                    defaults.set(baselines, forKey: "unreadBaselines")
                }
                if agent.connection != .connected { agent.connection = .connected }
            } catch let e as HermesError {
                if case .cancelled = e { return }
                agent.connection = .failed(e)
            } catch {}
        }
        if server.canListJobs {
            do {
                agent.jobs = try await agent.client.listJobs()
                agent.jobsError = nil
            } catch let e as HermesError {
                agent.jobsError = e
            } catch {}
        }
    }

    public func refreshAll() async {
        let disconnected = agents.filter { $0.server == nil }
        let connected = agents.filter { $0.server != nil }
        await withTaskGroup(of: Void.self) { group in
            for agent in disconnected { group.addTask { await self.connect(agent) } }
            for agent in connected { group.addTask { await self.refresh(agent) } }
        }
    }

    /// Connect everything, then stay live: a cheap poll of the newest sessions every few seconds
    /// while Cohort is frontmost (Hermes' REST API has no push channel for an API-key client), and
    /// a full per-platform refresh about once a minute.
    public func start() {
        guard refreshTask == nil else { return }
        refreshTask = Task {
            await connectAll()
            if selection == nil, let first = pinnedAgents.first ?? otherAgents.first { selection = .agent(first.id) }
            resumeBackgroundWork()
            for agent in agents where agent.server != nil { scanSourcesIfNeeded(agent) }
            var lastFull = Date()
            while !Task.isCancelled {
                let active = NSApp?.isActive ?? true
                try? await Task.sleep(for: .seconds(active ? 4 : 20))
                if Date().timeIntervalSince(lastFull) > (active ? 60 : 180) {
                    lastFull = Date()
                    await refreshAll()
                } else {
                    await pollAll()
                }
            }
        }
    }

    public func pollAll() async {
        await withTaskGroup(of: Void.self) { group in
            for agent in agents where agent.connection == .connected { group.addTask { await self.poll(agent) } }
        }
    }

    /// Merge the newest sessions; open chats that changed pull their new messages in.
    func poll(_ agent: AgentState) async {
        guard agent.server?.canBrowseHistory == true,
              let recent = try? await agent.client.listSessions(limit: 40).data else { return }
        var changed: [HermesSession] = []
        var sessions = agent.allSessions
        var index = Dictionary(uniqueKeysWithValues: sessions.enumerated().map { ($1.id, $0) })
        for s in recent {
            if let i = index[s.id] {
                let old = sessions[i]
                if old.message_count != s.message_count || old.activityDate != s.activityDate || old.title != s.title {
                    sessions[i] = s
                    changed.append(s)
                }
            } else {
                index[s.id] = sessions.count
                sessions.append(s)
                changed.append(s)
            }
            if let src = s.source?.lowercased(), !SessionClassifier.automatedSources.contains(src) {
                agent.activeSources?.insert(src)
            }
        }
        await checkRemoteWork(agent, changed: changed)
        guard !changed.isEmpty else { return }
        agent.allSessions = sessions
        for s in changed where SessionClassifier.kind(of: s) == .conversation {
            guard let c = conversations["\(agent.id)/\(s.id)"], c.isLoaded else { continue }
            await c.sync()
            if isDisplayed(c), NSApp?.isActive ?? true { markSeen(agent, sessionID: s.id) }
        }
    }

    /// The conversation currently on screen.
    func isDisplayed(_ c: ConversationState) -> Bool {
        conversation(for: selection) === c
    }

    // MARK: Rare sources

    private func knownSources(_ agent: AgentState) -> Set<String> {
        Set(defaults.stringArray(forKey: "knownSources.\(agent.id.uuidString)") ?? [])
    }

    /// Once a week, page through an agent's whole history to find chat platforms buried under
    /// cron runs (e.g. `oneshot`), so their chats are fetched by source from then on.
    func scanSourcesIfNeeded(_ agent: AgentState) {
        let key = "knownSourcesScanned.\(agent.id.uuidString)"
        guard Date().timeIntervalSince1970 - defaults.double(forKey: key) > 7 * 86_400 else { return }
        Task {
            guard let found = try? await agent.client.scanSources() else { return }
            defaults.set(Array(found), forKey: "knownSources.\(agent.id.uuidString)")
            defaults.set(Date().timeIntervalSince1970, forKey: key)
            if !found.isSubset(of: agent.activeSources ?? []) {
                agent.activeSources = (agent.activeSources ?? []).union(found)
                await refresh(agent)
            }
        }
    }

    // MARK: Conversations

    /// The conversation shown for the current selection (created lazily, cached).
    public func conversation(for item: SidebarItem?) -> ConversationState? {
        guard let item, let agent = agent(item.agentID) else { return nil }
        switch item {
        case .agent:
            if let draft = agent.draft { return draft }
            if let latest = agent.latest { return conversation(agent: agent, sessionID: latest.id) }
            return newDraft(for: agent)
        case .session(_, let id):
            return conversation(agent: agent, sessionID: id)
        case .routines:
            return nil
        }
    }

    private func conversation(agent: AgentState, sessionID: String) -> ConversationState {
        let key = "\(agent.id)/\(sessionID)"
        if let c = conversations[key] { return c }
        let c = ConversationState(agent: agent, sessionID: sessionID, app: self)
        conversations[key] = c
        return c
    }

    @discardableResult
    private func newDraft(for agent: AgentState) -> ConversationState {
        let c = ConversationState(agent: agent, sessionID: nil, app: self)
        agent.draft = c
        return c
    }

    public func startNewChat(in agent: AgentState? = nil) {
        guard let agent = agent ?? self.agent(selection?.agentID) ?? agents.first else { return }
        newDraft(for: agent)
        selection = .agent(agent.id)
    }

    /// Called when a draft obtains a server session id.
    func draftBecameSession(_ c: ConversationState, id: String) {
        conversations["\(c.agent.id)/\(id)"] = c
        if workingTurns[ObjectIdentifier(c)] != nil { workingTurns[ObjectIdentifier(c)]?.sessionID = id }
    }

    // MARK: Background work

    func turnStarted(_ c: ConversationState) {
        workingTurns[ObjectIdentifier(c)] = WorkingTurn(agentID: c.agent.id, sessionID: c.sessionID)
    }

    /// The agent is replying somewhere (or setting up a bot): its avatar looks busy.
    public func isWorking(_ agent: AgentState) -> Bool {
        workingTurns.values.contains { $0.agentID == agent.id }
            || remoteWork.keys.contains { $0.hasPrefix(agent.id.uuidString + "/") }
    }

    public func isWorking(_ agent: AgentState, session id: String) -> Bool {
        workingTurns.values.contains { $0.agentID == agent.id && $0.sessionID == id }
            || remoteWork["\(agent.id.uuidString)/\(id)"] != nil
    }

    /// Routine deliveries land as user turns that nobody answers.
    private static func isRoutineDelivery(_ m: HermesMessage) -> Bool {
        if case .cronDelivery = MessageWrapper.parse(m.text).kind { return true }
        return false
    }

    /// Hermes has no "busy" flag, so look at a recently active chat's newest message: a tool call,
    /// a tool result or an unanswered message means the agent is still on it.
    private func checkRemoteWork(_ agent: AgentState, changed: [HermesSession]) async {
        let now = Date()
        for s in changed where SessionClassifier.kind(of: s) == .conversation {
            let key = "\(agent.id.uuidString)/\(s.id)"
            guard let active = s.activityDate, now.timeIntervalSince(active) < 120,
                  !workingTurns.values.contains(where: { $0.agentID == agent.id && $0.sessionID == s.id }) else {
                remoteWork[key] = nil
                continue
            }
            guard let latest = try? await agent.client.messages(sessionID: s.id, limit: 1).messages.last else { continue }
            let midTurn = latest.role == "tool"
                || (latest.role == "assistant" && !(latest.tool_calls ?? []).isEmpty)
                || (latest.role == "user" && latest.timelineEvent == nil && !Self.isRoutineDelivery(latest))
            remoteWork[key] = midTurn ? now : nil
        }
        // Nothing new for two minutes: whatever it was has stopped.
        for (key, seen) in remoteWork where key.hasPrefix(agent.id.uuidString + "/") && now.timeIntervalSince(seen) > 120 {
            remoteWork[key] = nil
        }
    }

    func runStarted(_ run: PendingRun) {
        pendingRuns.removeAll { $0.runID == run.runID }
        pendingRuns.append(run)
        savePendingRuns()
        // A brand-new chat shows up in the sidebar (with its "working" dots) straight away.
        if let agent = agent(run.agentID) { Task { await poll(agent) } }
    }

    func runEnded(_ runID: String) {
        guard pendingRuns.contains(where: { $0.runID == runID }) else { return }
        pendingRuns.removeAll { $0.runID == runID }
        savePendingRuns()
    }

    private func savePendingRuns() {
        defaults.set(try? JSONEncoder().encode(pendingRuns), forKey: "pendingRuns")
    }

    /// After launch: follow runs that were still going when Cohort quit, and keep watching for
    /// bots that were being set up.
    private func resumeBackgroundWork() {
        for run in pendingRuns {
            guard let agent = agent(run.agentID), agent.server?.supportsRuns == true else {
                runEnded(run.runID)
                continue
            }
            conversation(agent: agent, sessionID: run.sessionID).resume(run)
        }
        for bot in pendingBots where bot.failure == nil { watch(bot) }
    }

    /// Called when a turn finishes — refresh previews and promote the draft into the list.
    func turnFinished(_ c: ConversationState) async {
        workingTurns[ObjectIdentifier(c)] = nil
        await refresh(c.agent)
        await c.sync()
        if c.agent.draft === c, let id = c.sessionID, c.agent.conversations.contains(where: { $0.id == id }) {
            c.agent.draft = nil
            if selection == .agent(c.agent.id) { selection = .session(agent: c.agent.id, id: id) }
        }
        if let id = c.sessionID { markSeen(c.agent, sessionID: id) }
    }

    /// Hide a chat on the server (kept and resumable — the non-destructive alternative to delete).
    public func archiveSession(_ agent: AgentState, _ session: HermesSession) async {
        do {
            try await agent.client.setArchived(session.id, true)
            agent.allSessions.removeAll { $0.id == session.id }
            if selection == .session(agent: agent.id, id: session.id) { selection = .agent(agent.id) }
        } catch {
            NSSound.beep()
        }
    }

    public func deleteSession(_ agent: AgentState, _ session: HermesSession) async {
        do {
            try await agent.client.deleteSession(session.id)
            agent.allSessions.removeAll { $0.id == session.id }
            conversations["\(agent.id)/\(session.id)"] = nil
            if selection == .session(agent: agent.id, id: session.id) { selection = .agent(agent.id) }
        } catch {
            NSSound.beep()
        }
    }

    // MARK: Routines

    public func showRoutines(_ agent: AgentState, job: String? = nil) {
        selection = .routines(agent: agent.id, job: job)
    }

    func refreshJobs(_ agent: AgentState) async {
        guard agent.server?.canListJobs == true else { return }
        if let jobs = try? await agent.client.listJobs() { agent.jobs = jobs; agent.jobsError = nil }
    }

    // MARK: New bots

    /// Agents that can create a profile on their server (any connected agent can run the CLI;
    /// prefer the primary profile).
    public var botHosts: [AgentState] {
        agents.filter { $0.connection == .connected && $0.server?.canBrowseHistory == true }
            .sorted { ($0.account.endpoint.profile == nil ? 0 : 1) < ($1.account.endpoint.profile == nil ? 0 : 1) }
    }

    /// Start setting up a bot and return as soon as the agent has been asked (a second or two).
    ///
    /// Hermes has no profile-creation endpoint on the API server, so the host agent runs
    /// `hermes profile create … --clone` in a visible "Create bot" chat. A clone copies config,
    /// `.env` (so the new profile shares this key) and SOUL, but not Discord/Telegram tokens.
    /// The bot shows in the sidebar as "Setting up…" until `/p/<name>/health` answers, then it's
    /// connected. The work runs on the server, so quitting Cohort doesn't interrupt it.
    public func startCreatingBot(displayName: String, purpose: String, on host: AgentState) async throws {
        let name = ProfileDiscovery.profileID(from: displayName)
        guard ProfileDiscovery.isValidProfileID(name) else {
            throw HermesError.server(status: 400, message: "Use letters, numbers and dashes for the bot’s name.", code: nil)
        }
        let base = host.account.endpoint.baseURL
        if pendingBots.contains(where: { $0.profile == name && $0.baseURL == base && $0.failure == nil }) {
            throw HermesError.server(status: 409, message: "“\(displayName)” is already being set up.", code: nil)
        }
        if await ProfileDiscovery.exists(name, at: base) {
            throw HermesError.server(status: 409, message: "A bot called “\(name)” already exists on this server.", code: nil)
        }
        guard host.server != nil else { throw HermesError.server(status: 503, message: "\(host.displayName) isn’t connected.", code: nil) }
        let session = try await host.client.createSession(title: "Create bot “\(displayName)”")
        let chat = conversation(agent: host, sessionID: session.id)
        chat.markLoaded()
        chat.send(ProfileDiscovery.createPrompt(profile: name, displayName: displayName, purpose: purpose))
        pendingBots.removeAll { $0.profile == name && $0.baseURL == base }
        let bot = PendingBot(displayName: displayName, profile: name, baseURL: base, hostID: host.id,
                             sessionID: session.id, startedAt: .now)
        pendingBots.append(bot)
        savePendingBots()
        Task { await refresh(host) }
        watch(bot)
    }

    /// Poll until the new profile answers, then connect it. Gives up if the agent stops working
    /// without creating it, or after 20 minutes.
    private func watch(_ bot: PendingBot) {
        Task {
            var idleSince: Date?
            while let current = pendingBots.first(where: { $0.id == bot.id }), current.failure == nil {
                guard let host = agent(current.hostID) else { return failBot(current, "The agent that was setting it up was removed.") }
                if await ProfileDiscovery.exists(current.profile, at: current.baseURL) {
                    return await finishBot(current, host: host)
                }
                if isWorking(host, session: current.sessionID) { idleSince = nil } else if idleSince == nil { idleSince = .now }
                if let idleSince, Date().timeIntervalSince(idleSince) > 90 {
                    return failBot(current, "\(host.displayName) finished without creating “\(current.profile)”. Open the chat to see what happened.")
                }
                if Date().timeIntervalSince(current.startedAt) > 20 * 60 {
                    return failBot(current, "“\(current.profile)” didn’t come online within 20 minutes.")
                }
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    private func finishBot(_ bot: PendingBot, host: AgentState) async {
        let endpoint = HermesEndpoint(baseURL: bot.baseURL, profile: bot.profile)
        dismissedProfiles.remove(dismissKey(endpoint))
        defaults.set(Array(dismissedProfiles), forKey: "dismissedProfiles")
        let agent = agents.first { $0.account.endpoint == endpoint }
            ?? addAgentUnverified(endpoint: endpoint, apiKey: secrets.key(for: host.id) ?? "", name: bot.displayName)
        withAnimation(.smooth) { pendingBots.removeAll { $0.id == bot.id } }
        savePendingBots()
        await connect(agent)
    }

    private func failBot(_ bot: PendingBot, _ message: String) {
        guard let i = pendingBots.firstIndex(where: { $0.id == bot.id }) else { return }
        pendingBots[i].failure = message
        savePendingBots()
    }

    public func dismissPendingBot(_ bot: PendingBot) {
        withAnimation(.smooth) { pendingBots.removeAll { $0.id == bot.id } }
        savePendingBots()
    }

    /// Open the chat where the host agent is setting the bot up.
    public func showSetupChat(_ bot: PendingBot) {
        selection = .session(agent: bot.hostID, id: bot.sessionID)
    }

    private func savePendingBots() {
        defaults.set(try? JSONEncoder().encode(pendingBots), forKey: "pendingBots")
    }

    // MARK: Hide Personal Info

    @ObservationIgnored private var redactionCache: [String: String] = [:]

    /// `text` as it should appear on screen: unchanged, or masked while Hide Personal Info is on.
    public func shown(_ text: String) -> String {
        guard appearance.hidePersonalInfo, !text.isEmpty else { return text }
        if let hit = redactionCache[text] { return hit }
        if redactionCache.count > 4_000 { redactionCache.removeAll() }
        let out = redactor.redact(text)
        redactionCache[text] = out
        return out
    }

    /// Your servers' names are masked everywhere; your bots' names never are.
    private var redactor: Redactor {
        var terms: [String] = []
        for agent in agents {
            guard let host = agent.account.endpoint.baseURL.host(), !host.allSatisfy({ $0.isNumber || $0 == "." }),
                  host != "localhost" else { continue }
            terms.append(host)
            terms += host.split(separator: ".").dropLast(host.hasSuffix(".ts.net") ? 2 : 1).map(String.init)
        }
        var keep: Set<String> = ["Hermes", "Cohort"]
        for agent in agents {
            keep.insert(agent.displayName)
            if let p = agent.account.endpoint.profile { keep.insert(p) }
        }
        return Redactor(terms: terms, keep: keep)
    }

    // MARK: Unread

    public func isUnread(_ agent: AgentState, _ s: HermesSession) -> Bool {
        guard let t = s.activityDate?.timeIntervalSince1970,
              let baseline = baselines[agent.id.uuidString] else { return false }
        let last = max(seen["\(agent.id)/\(s.id)"] ?? 0, baseline)
        return t > last + 1
    }

    public func agentHasUnread(_ agent: AgentState) -> Bool {
        agent.conversations.prefix(10).contains { isUnread(agent, $0) }
    }

    func markSeen(_ agent: AgentState, sessionID: String) {
        let t = agent.allSessions.first(where: { $0.id == sessionID })?.activityDate?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
        seen["\(agent.id)/\(sessionID)"] = max(t, Date().timeIntervalSince1970)
        defaults.set(seen, forKey: "seenActivity")
    }
}

extension NSImage {
    func squareThumbnail(_ side: CGFloat) -> NSImage {
        let out = NSImage(size: NSSize(width: side, height: side))
        out.lockFocus()
        let s = min(size.width, size.height)
        let src = NSRect(x: (size.width - s) / 2, y: (size.height - s) / 2, width: s, height: s)
        draw(in: NSRect(x: 0, y: 0, width: side, height: side), from: src, operation: .copy, fraction: 1)
        out.unlockFocus()
        return out
    }
}
