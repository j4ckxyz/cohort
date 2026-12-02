import AppKit
import CryptoKit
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

/// One Hermes server: the bots reached with one sign-in, or with API keys at one address.
public struct HermesServer: Identifiable {
    public let id: String
    public let baseURL: URL
    /// Nil when it's reached with API keys.
    public let signIn: GatewaySignIn?
    public var agents: [AgentState]

    static func id(of account: AgentAccount) -> String { account.signIn?.id.uuidString ?? account.endpoint.baseURL.absoluteString }

    public var host: String { HermesEndpoint(baseURL: baseURL).displayHost }

    /// "my-server" for my-server.tailnet.ts.net; addresses and ports stay whole.
    public var shortName: String {
        guard baseURL.port == nil, let host = baseURL.host(), !host.contains(":"),
              !host.allSatisfy({ $0.isNumber || $0 == "." }) else { return host }
        return String(host.prefix { $0 != "." })
    }

    public enum Status: Equatable { case connected, connecting, signedOut, needsKey, offline(HermesError) }

    public var status: Status {
        if agents.contains(where: \.needsSignIn) { return .signedOut }
        if agents.contains(where: { $0.connection == .connected }) { return .connected }
        if agents.contains(where: { $0.connection == .connecting || $0.connection == .idle }) { return .connecting }
        if let e = agents.first(where: { !$0.isLocked })?.connection.error { return .offline(e) }
        return .needsKey
    }
}

/// Live state for one agent (a Hermes profile).
@Observable
public final class AgentState: Identifiable {
    public let id: UUID
    public var account: AgentAccount
    public private(set) var client: any HermesTransport
    public var connection: ConnectionState = .idle
    public var server: ServerInfo?
    /// Every session the server returned (including cron/sub-agent/empty).
    public var allSessions: [HermesSession] = []
    public var jobs: [HermesJob] = []
    public var jobsError: HermesError?
    public var customAvatar: NSImage?
    /// A new chat that has not been sent yet (or is mid-first-turn).
    var draft: ConversationState?
    /// A draft you were typing when a message sent from somewhere else took its place.
    @ObservationIgnored var heldDraft: ConversationState?
    /// The draft wasn't asked for (there was nothing else to show), so a real chat may replace it.
    @ObservationIgnored var draftIsPlaceholder = false
    /// Sources that returned conversations last time; nil until the first full probe.
    var activeSources: Set<String>?
    /// What this bot can run, do and use; loaded when something needs to show it.
    public internal(set) var modelOptions: ModelOptions?
    public internal(set) var skills: [HermesSkill]?
    public internal(set) var toolsets: [HermesToolset]?
    /// What can be run by typing `/name`; nil until asked, empty where the server runs none.
    public internal(set) var commands: [SlashCommand]?
    @ObservationIgnored var commandsLoaded = Date.distantPast
    /// Counts connection attempts, so a slow one can't overwrite the result of a newer one.
    @ObservationIgnored var attempt = 0

    init(account: AgentAccount, apiKey: String) {
        self.id = account.id
        self.account = account
        self.client = HermesClient(endpoint: account.endpoint, apiKey: apiKey)
    }

    init(account: AgentAccount, connection: GatewayConnection) {
        self.id = account.id
        self.account = account
        self.client = GatewayClient(connection: connection, profile: account.endpoint.profile)
    }

    func updateKey(_ key: String) {
        client = HermesClient(endpoint: account.endpoint, apiKey: key)
    }

    /// Reach this bot through the gateway from now on.
    func use(_ connection: GatewayConnection, at endpoint: HermesEndpoint, signIn: GatewaySignIn) {
        account.endpoint = endpoint
        account.signIn = signIn
        client = GatewayClient(connection: connection, profile: endpoint.profile)
        server = nil
        commands = nil
        commandsLoaded = .distantPast
        attempt += 1
        self.connection = .idle
    }

    public var displayName: String {
        if let n = account.customName, !n.isEmpty { return n }
        // A gateway knows the name its owner gave the bot.
        if server?.gateway != nil, let name = server?.agentModelName, name != "hermes-agent", name != account.endpoint.profile { return name }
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

    /// Conversations for the sidebar: pinned chats first.
    public var listedConversations: [HermesSession] { Self.pinnedFirst(conversations) }

    static func pinnedFirst(_ sessions: [HermesSession]) -> [HermesSession] {
        sessions.filter { $0.pinned == true } + sessions.filter { $0.pinned != true }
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

    /// The gateway no longer accepts this Mac's session: the password has to be entered again.
    public var needsSignIn: Bool { connection == .failed(.signInExpired) }

    /// Waiting for you to enter something.
    public var isLocked: Bool { needsKey || needsSignIn }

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
    public var selection: SidebarItem? {
        didSet {
            guard selection != oldValue else { return }
            shownChats.removeAll()
            if let selection, let data = try? JSONEncoder().encode(selection) { defaults.set(data, forKey: "selection") }
        }
    }
    /// Something went wrong that isn't about the chat on screen.
    public var alert: AppAlert?
    public var searchText = ""
    public var showInspector = true
    public var presentingAddServer = false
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
    /// One live connection per gateway sign-in.
    @ObservationIgnored private var gateways: [UUID: GatewayConnection] = [:]
    /// Per sign-in: saving renewed sessions, and listening for changed chats.
    @ObservationIgnored private var gatewayTasks: [UUID: [Task<Void, Never>]] = [:]
    /// Hosts whose profile roster was already looked up this launch.
    @ObservationIgnored private var discoveredHosts: Set<String> = []
    /// "<base url>|<profile>" the user removed, so discovery doesn't bring them back.
    private var dismissedProfiles: Set<String>
    /// By sign-in.
    private var serverStatus: [UUID: GatewayStatus] = [:]
    /// Turns in progress, by conversation: drives the working avatar and the sidebar's "typing" line.
    private var workingTurns: [ObjectIdentifier: WorkingTurn] = [:]
    /// Chats where the agent is mid-reply for someone else (Discord, another app, an earlier launch),
    /// by "<agent>/<session>", with when that was last seen.
    private var remoteWork: [String: Date] = [:]
    /// Server-side runs Cohort is following; saved so a relaunch picks them up again.
    @ObservationIgnored private var pendingRuns: [PendingRun]
    /// Bots being set up on a server. They show in the sidebar until they come online.
    public private(set) var pendingBots: [PendingBot]

    /// The chat an agent's own row is showing. Kept while that row is selected, so a message
    /// arriving in another chat can't swap the one you're reading or typing in.
    @ObservationIgnored private var shownChats: [UUID: String] = [:]
    /// Chats archived or deleted from here, and when: a list fetched before that still has them.
    @ObservationIgnored private var removedChats: [String: Date] = [:]
    /// Runs being followed since launch, so reconnecting doesn't follow them twice.
    @ObservationIgnored private var followedRuns: Set<String> = []
    @ObservationIgnored private var sentAsCache: [String: String]?
    /// The window a shortcut opens over other apps.
    @ObservationIgnored public private(set) lazy var miniChat = MiniChat(model: self)
    /// Brings the main window up, opening it if it's closed. Set by the app.
    @ObservationIgnored public var showMainWindow: () -> Void = {}
    /// `showMainWindow` does something: the window has been on screen once, and left its way of opening itself here.
    @ObservationIgnored public var canShowMainWindow = false

    /// The Dock icon was clicked. True leaves opening a window to the system.
    ///
    /// With no window on screen that is ours to do, when we can. We can't before the main window has been up
    /// once (the app came back with only a chat's window, say), and claiming to left the click doing nothing.
    public func dockIconClicked(hasVisibleWindows: Bool) -> Bool {
        guard !hasVisibleWindows, canShowMainWindow else { return true }
        showMainWindow()
        return false
    }
    /// Chats whose turn from this Mac is just ending: nobody else is working in them.
    @ObservationIgnored private var settling: Set<String> = []
    @ObservationIgnored public var notifier: (any Notifier)?
    /// Chats open in windows of their own.
    @ObservationIgnored private var windowChats: [ConversationState] = []
    @ObservationIgnored var mainWindowOpen = true
    /// Cohort is the frontmost app. Replaced in tests.
    @ObservationIgnored var isAppActive: () -> Bool = { NSApp?.isActive ?? true }

    public struct AppAlert: Equatable {
        public var title: String
        public var message: String
    }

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
            let agent = account.signIn.map { AgentState(account: account, connection: gateway($0, at: account.endpoint.baseURL)) }
                ?? AgentState(account: account, apiKey: secrets.key(for: account.id) ?? "")
            agent.customAvatar = loadAvatar(account.id)
            agents.append(agent)
        }
        if let problem = store.loadProblem { alert = AppAlert(title: "Some Agents Couldn’t Be Loaded", message: problem) }
    }

    #if COHORT_DEV_SEED
    /// Testing builds only (`COHORT_DEV_SEED=1 Scripts/build-app.sh`): if there are no agents and a
    /// one-time `cohort-seed.json` ({"server", "apiKey", "profile"?}) sits in the sandbox temp dir,
    /// run exactly what the setup page's Connect button runs, then delete the file. An optional
    /// "keys" object ({"profile": "key"}) then gives the other profiles found on that server their keys.
    public func seedFromDevFileIfNeeded() async {
        let url = FileManager.default.temporaryDirectory.appending(path: "cohort-seed.json")
        guard let data = try? Data(contentsOf: url) else { return }
        try? FileManager.default.removeItem(at: url)
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let server = obj["server"] as? String, let key = obj["apiKey"] as? String else { return }
        let profileKeys = obj["keys"] as? [String: String] ?? [:]
        guard agents.isEmpty else {
            // Agents already set up but their keys couldn't be read: give that server's agents the key.
            let base = (try? HermesEndpoint.parse(server, profile: nil))?.baseURL
            for agent in agents where agent.account.endpoint.baseURL == base && (secrets.key(for: agent.id) ?? "").isEmpty {
                secrets.setKey(key, for: agent.id)
                agent.updateKey(key)
            }
            return
        }
        let added = try? await addAgent(address: server, profile: obj["profile"] as? String, apiKey: key)
        for agent in agents where agent !== added {
            if let profile = agent.account.endpoint.profile, let profileKey = profileKeys[profile] {
                await updateKey(agent, key: profileKey)
            }
        }
        selection = added.map { .agent($0.id) } ?? selection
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
                if $0.isLocked != $1.isLocked { return !$0.isLocked }
                return ($0.latest?.activityDate ?? $0.account.addedAt) > ($1.latest?.activityDate ?? $1.account.addedAt)
            }
    }

    private func filtered(_ list: [AgentState]) -> [AgentState] {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return list }
        return list.filter { a in
            a.displayName.localizedCaseInsensitiveContains(q)
                || a.conversations.contains { Self.matches($0, q) }
        }
    }

    public func agent(_ id: UUID?) -> AgentState? { agents.first { $0.id == id } }

    /// Validate credentials against the server and add the agent. Throws a presentable error.
    public func addAgent(address: String, profile: String?, apiKey: String) async throws -> AgentState {
        let endpoint = try HermesEndpoint.parse(address, profile: profile)
        if let existing = agents.first(where: { $0.account.endpoint == endpoint }) {
            guard existing.account.signIn == nil else { throw HermesError.apiKeyForGateway }
            // Already listed (e.g. discovered and waiting for a key): just try the new key on it.
            guard existing.connection.error != nil else {
                throw HermesError.server(status: 409, message: "This agent is already added.", code: nil)
            }
            _ = try await HermesClient(endpoint: endpoint, apiKey: apiKey).negotiate()
            await updateKey(existing, key: apiKey)
            selection = .agent(existing.id)
            return existing
        }
        let client = HermesClient(endpoint: endpoint, apiKey: apiKey)
        let info = try await client.negotiate()
        dismissedProfiles.remove(dismissKey(endpoint))
        defaults.set(Array(dismissedProfiles), forKey: "dismissedProfiles")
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

    // MARK: Gateway

    /// The connection for a sign-in, made the first time it's needed.
    private func gateway(_ signIn: GatewaySignIn, at base: URL) -> GatewayConnection {
        if let g = gateways[signIn.id] { return g }
        let saved = secrets.key(for: signIn.id).flatMap { try? JSONDecoder().decode([String: String].self, from: Data($0.utf8)) } ?? [:]
        // Saved one at a time and in order: an old session overwriting a renewed one would sign you out.
        let (renewed, renew) = AsyncStream<[String: String]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let g = GatewayConnection(baseURL: base, cookies: saved) { renew.yield($0) }
        gateways[signIn.id] = g
        gatewayTasks[signIn.id] = [Task { [weak self] in
            for await cookies in renewed { self?.saveSession(cookies, signIn.id) }
        }]
        return g
    }

    private func saveSession(_ cookies: [String: String], _ id: UUID) {
        guard gateways[id] != nil, let data = try? JSONEncoder().encode(cookies) else { return }
        secrets.setKey(String(decoding: data, as: UTF8.self), for: id)
    }

    /// Hear about changed chats from the gateway instead of asking every few seconds.
    private func listen(_ id: UUID) {
        guard let g = gateways[id], gatewayTasks[id]?.count == 1 else { return }
        gatewayTasks[id]?.append(Task { [weak self] in
            for await _ in await g.changes() {
                guard !Task.isCancelled else { return }
                await self?.gatewayChanged(id)
                // A busy server announces changes constantly; newer ones wait here meanwhile.
                try? await Task.sleep(for: Self.gatewayPause)
            }
        })
    }

    static var gatewayPause: Duration = .seconds(3)

    private func gatewayChanged(_ id: UUID) async {
        for agent in agents where agent.account.signIn?.id == id {
            if agent.connection == .connected {
                await poll(agent)
            } else if !agent.isLocked, agent.connection != .connecting {
                await connect(agent)
            }
        }
    }

    private func forgetGateway(_ id: UUID) {
        let g = gateways.removeValue(forKey: id)
        gatewayTasks.removeValue(forKey: id)?.forEach { $0.cancel() }
        serverStatus[id] = nil
        secrets.removeKey(for: id)
        // End the session on the server too.
        Task { await g?.signOut() }
    }

    /// Sign in to a gateway and add every bot on it. Signing in again to one that's already here renews
    /// its session. Bots of the same server that were added with an API key move over, keeping their
    /// name, picture, pin and what you've read.
    @discardableResult
    public func signIn(address: String, username: String, password: String) async throws -> AgentState {
        let base = try HermesEndpoint.parse(address).baseURL
        let existing = agents.first { $0.account.signIn != nil && $0.account.endpoint.baseURL == base }
        let signIn = GatewaySignIn(id: existing?.account.signIn?.id ?? UUID(), username: username)
        let g = gateway(signIn, at: base)
        do {
            try await g.signIn(username: username, password: password)
        } catch {
            if existing == nil { forgetGateway(signIn.id) }
            // A page's address copied from a browser (…/chat): try the server it's on.
            if existing == nil, case HermesError.notHermes = error, !base.path().isEmpty, base.path() != "/",
               var comps = URLComponents(url: base, resolvingAgainstBaseURL: false) {
                comps.path = ""
                if let root = comps.string { return try await self.signIn(address: root, username: username, password: password) }
            }
            throw error
        }
        saveSession(await g.cookies, signIn.id)
        let profiles: [GatewayProfile]
        do {
            profiles = try await g.profiles()
        } catch {
            if existing == nil { forgetGateway(signIn.id) }
            throw error
        }
        if existing == nil {
            // Asked for again, so bots removed earlier come back.
            showHidden(at: base)
        }
        for agent in agents where agent.account.signIn?.id == signIn.id { agent.account.signIn = signIn }
        discoveredHosts.insert(base.absoluteString)
        await add(profiles, signIn, at: base, through: g)
        persist()
        let mine = agents.filter { $0.account.signIn?.id == signIn.id }
        guard let first = mine.first(where: { $0.account.endpoint.profile == nil }) ?? mine.first else {
            forgetGateway(signIn.id)
            throw HermesError.notHermes(detail: "It has no bots.")
        }
        if existing == nil || selection == nil { selection = .agent(first.id) }
        await withTaskGroup(of: Void.self) { group in
            for agent in mine { group.addTask { await self.connect(agent) } }
        }
        if refreshTask != nil { listen(signIn.id) }
        return first
    }

    /// Add the bots that aren't here yet.
    @discardableResult
    private func add(_ profiles: [GatewayProfile], _ signIn: GatewaySignIn, at base: URL, through g: GatewayConnection) async -> [AgentState] {
        var added: [AgentState] = []
        for p in profiles.sorted(by: { $0.isDefault && !$1.isDefault }) {
            let endpoint = HermesEndpoint(baseURL: base, profile: p.name)
            guard !agents.contains(where: { $0.account.endpoint == endpoint && $0.account.signIn != nil }),
                  !dismissedProfiles.contains(dismissKey(endpoint)), !p.isParked else { continue }
            // The same bot, added with a key: its API server is on the same machine, on another port.
            if let old = agents.first(where: { $0.account.signIn == nil && $0.account.endpoint.profile == endpoint.profile
                && $0.account.endpoint.baseURL.host() == base.host() }), await hasSameChats(old, as: GatewayClient(connection: g, profile: p.name)) {
                old.use(g, at: endpoint, signIn: signIn)
                secrets.removeKey(for: old.id)
                // Replies in progress were the API server's to follow. They end up in the chat either way.
                for run in pendingRuns where run.agentID == old.id { runEnded(run.runID) }
                added.append(old)
                continue
            }
            let agent = AgentState(account: AgentAccount(endpoint: endpoint, signIn: signIn), connection: g)
            agents.append(agent)
            added.append(agent)
        }
        return added
    }

    /// Two Hermes servers can share a machine. If we know the bot's chats, the gateway has to have some of them.
    private func hasSameChats(_ agent: AgentState, as other: GatewayClient) async -> Bool {
        guard !agent.allSessions.isEmpty, let theirs = try? await other.listSessions(limit: 100).data else { return true }
        return !Set(agent.allSessions.map(\.id)).isDisjoint(with: theirs.map(\.id))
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
        if let signIn = agent.account.signIn {
            guard let g = gateways[signIn.id], let profiles = try? await g.profiles(), gateways[signIn.id] != nil else { return }
            let found = await add(profiles, signIn, at: base, through: g)
            if !found.isEmpty { persist() }
            for agent in found { await connect(agent) }
            return
        }
        guard let names = await ProfileDiscovery.discover(near: agent.account.endpoint) else { return }
        let donorKey = secrets.key(for: agent.id) ?? ""
        for name in names {
            let endpoint = HermesEndpoint(baseURL: base, profile: name)
            guard !agents.contains(where: { $0.account.endpoint == endpoint }), !isReachedThroughGateway(endpoint),
                  !dismissedProfiles.contains(dismissKey(endpoint)) else { continue }
            let shared = (try? await HermesClient(endpoint: endpoint, apiKey: donorKey).negotiate()) != nil
            // The server may have been removed meanwhile.
            guard self.agent(agent.id) != nil else { return }
            let found = addAgentUnverified(endpoint: endpoint, apiKey: shared ? donorKey : "")
            await connect(found)
        }
    }

    private func isReachedThroughGateway(_ endpoint: HermesEndpoint) -> Bool {
        agents.contains { $0.account.signIn != nil && $0.account.endpoint.profile == endpoint.profile
            && $0.account.endpoint.baseURL.host() == endpoint.baseURL.host() }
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

    /// Forget a bot on this Mac, and don't find it again.
    public func removeAgent(_ agent: AgentState) {
        dismissedProfiles.insert(dismissKey(agent.account.endpoint))
        defaults.set(Array(dismissedProfiles), forKey: "dismissedProfiles")
        forget(agent)
        if selection?.agentID == agent.id { selection = agents.first.map { .agent($0.id) } }
        persist()
        updateBadge()
    }

    /// Everything kept about a bot.
    private func forget(_ agent: AgentState) {
        // Replies go on at the server; this Mac stops following them.
        agent.attempt += 1
        for c in conversations.values where c.agent === agent { c.abandon() }
        agent.draft?.abandon()
        conversations = conversations.filter { $0.value.agent !== agent }
        for run in pendingRuns where run.agentID == agent.id { runEnded(run.runID) }
        remoteWork = remoteWork.filter { !$0.key.hasPrefix(agent.id.uuidString + "/") }
        workingTurns = workingTurns.filter { $0.value.agentID != agent.id }
        if pendingBots.contains(where: { $0.hostID == agent.id }) {
            pendingBots.removeAll { $0.hostID == agent.id }
            savePendingBots()
        }
        expandedAgents.remove(agent.id)
        for s in agent.allSessions { notifier?.clear(id: "\(agent.id)/\(s.id)") }
        secrets.removeKey(for: agent.id)
        if let url = store.avatarURL(for: agent.id) { try? FileManager.default.removeItem(at: url) }
        agents.removeAll { $0.id == agent.id }
        if let id = agent.account.signIn?.id, !agents.contains(where: { $0.account.signIn?.id == id }) {
            forgetGateway(id)
            discoveredHosts.remove(agent.account.endpoint.baseURL.absoluteString)
        }
    }

    // MARK: Servers

    /// The Hermes servers Cohort is connected to, in the order they were added.
    public var servers: [HermesServer] {
        var found: [HermesServer] = []
        for agent in agents {
            let id = HermesServer.id(of: agent.account)
            if let i = found.firstIndex(where: { $0.id == id }) { found[i].agents.append(agent) }
            else { found.append(HermesServer(id: id, baseURL: agent.account.endpoint.baseURL, signIn: agent.account.signIn, agents: [agent])) }
        }
        return found
    }

    /// What a server last said about itself.
    public func status(of server: HermesServer) -> GatewayStatus? { server.signIn.flatMap { serverStatus[$0.id] } }

    /// Ask every server how it's doing.
    public func refreshServerStatus() async {
        await withTaskGroup(of: Void.self) { group in
            for (id, g) in gateways {
                group.addTask {
                    guard let status = await g.serverStatus() else { return }
                    await self.keep(status, for: id)
                }
            }
        }
    }

    private func keep(_ status: GatewayStatus, for id: UUID) {
        if gateways[id] != nil, serverStatus[id] != status { serverStatus[id] = status }
    }

    /// Log out of a server (or, with API keys, disconnect from it): end this Mac's session and forget
    /// its bots. Nothing on the server is deleted.
    public func logOut(of server: HermesServer) {
        let leaving = agents.filter { HermesServer.id(of: $0.account) == server.id }
        for agent in leaving { forget(agent) }
        // Connecting again brings back everything, also bots that were hidden.
        showHidden(at: server.baseURL)
        if let id = selection?.agentID, leaving.contains(where: { $0.id == id }) {
            selection = (pinnedAgents.first ?? otherAgents.first).map { .agent($0.id) }
        }
        persist()
        updateBadge()
    }

    /// How many of a server's bots were removed from Cohort.
    public func hiddenBots(on server: HermesServer) -> Int {
        dismissedProfiles.count { $0.hasPrefix(server.baseURL.absoluteString + "|") }
    }

    private func showHidden(at base: URL) {
        dismissedProfiles = dismissedProfiles.filter { !$0.hasPrefix(base.absoluteString + "|") }
        defaults.set(Array(dismissedProfiles), forKey: "dismissedProfiles")
        discoveredHosts.remove(base.absoluteString)
    }

    /// Bring back the bots that were removed from Cohort.
    public func restoreHiddenBots(on server: HermesServer) async {
        guard let agent = server.agents.first(where: { $0.connection == .connected }) else { return }
        showHidden(at: server.baseURL)
        await discoverSiblings(of: agent)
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
        agent.attempt += 1
        let attempt = agent.attempt
        // A bot waiting for a key keeps its key field: swapping it for a spinner on every retry
        // would throw away what's been typed.
        if !agent.isLocked { agent.connection = .connecting }
        do {
            let server = try await agent.client.negotiate()
            guard attempt == agent.attempt else { return }
            agent.server = server
            agent.activeSources = nil
            agent.connection = .connected
            await refresh(agent)
            resumeRuns(of: agent)
            if refreshTask != nil { scanSourcesIfNeeded(agent) }
            await discoverSiblings(of: agent)
        } catch {
            guard attempt == agent.attempt else { return }
            agent.connection = .failed(error as? HermesError ?? .decoding(error.localizedDescription))
        }
    }

    public func refresh(_ agent: AgentState) async {
        guard let server = agent.server else { return }
        if server.canBrowseHistory {
            let asked = Date()
            let knownThen = Set(agent.allSessions.map(\.id))
            do {
                // Full probe of every known platform on first load, then only the ones in use.
                let probe = (agent.activeSources ?? HermesClient.conversationalSources).union(knownSources(agent))
                let result = try await agent.client.listConversations(probing: probe)
                // A platform that couldn't be listed this time keeps the chats we had, and is asked again.
                agent.activeSources = result.activeSources.union(result.failedSources)
                if baselines[agent.id.uuidString] == nil {
                    baselines[agent.id.uuidString] = Date().timeIntervalSince1970
                    defaults.set(baselines, forKey: "unreadBaselines")
                }
                if agent.connection != .connected { agent.connection = .connected }
                let listed = Set(result.sessions.map(\.id))
                let kept = agent.allSessions.filter { old in
                    !listed.contains(old.id)
                        && (result.failedSources.contains(old.source?.lowercased() ?? "") || !knownThen.contains(old.id))
                }
                await update(agent, to: result.sessions + kept, asked: asked)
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

    /// Connect everything, then stay live. Gateways announce changes (`listen`). With an API key: a cheap poll of the newest sessions every few seconds
    /// while Cohort is frontmost (Hermes' REST API has no push channel for an API-key client), and
    /// a full per-platform refresh about once a minute.
    public func start() {
        guard refreshTask == nil else { return }
        refreshTask = Task {
            await connectAll()
            for id in gateways.keys { listen(id) }
            if selection == nil { selection = lastSelection ?? (pinnedAgents.first ?? otherAgents.first).map { .agent($0.id) } }
            for bot in pendingBots where bot.failure == nil { watch(bot) }
            for agent in agents where agent.server != nil { scanSourcesIfNeeded(agent) }
            var lastFull = Date(), lastGateway = Date()
            while !Task.isCancelled {
                let active = NSApp?.isActive ?? true
                try? await Task.sleep(for: .seconds(active ? 4 : 20))
                if Date().timeIntervalSince(lastFull) > (active ? 60 : 180) {
                    lastFull = Date()
                    await refreshAll()
                } else {
                    // Gateways say when something changed; asking now and then catches what they missed.
                    let gatewaysToo = Date().timeIntervalSince(lastGateway) > (active ? 30 : 120)
                    if gatewaysToo { lastGateway = Date() }
                    await pollAll(gatewaysToo: gatewaysToo)
                }
            }
        }
    }

    public func pollAll(gatewaysToo: Bool = true) async {
        await withTaskGroup(of: Void.self) { group in
            for agent in agents where agent.connection == .connected && (gatewaysToo || agent.account.signIn == nil) { group.addTask { await self.poll(agent) } }
        }
    }

    /// Merge the newest sessions.
    func poll(_ agent: AgentState) async {
        let asked = Date()
        guard agent.server?.canBrowseHistory == true,
              let recent = try? await agent.client.listSessions(limit: 40).data else { return }
        for s in recent {
            if let src = s.source?.lowercased(), !SessionClassifier.automatedSources.contains(src) {
                agent.activeSources?.insert(src)
            }
        }
        // Read only now: chats may have come and gone while we waited.
        let fresh = Dictionary(recent.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let known = Set(agent.allSessions.map(\.id))
        await update(agent, to: agent.allSessions.map { fresh[$0.id] ?? $0 } + recent.filter { !known.contains($0.id) }, asked: asked)
    }

    /// Take on a newer list of chats, fetched at `asked`. Open chats that changed pull their new
    /// messages in, whichever kind of refresh noticed first.
    private func update(_ agent: AgentState, to list: [HermesSession], asked: Date) async {
        let list = list.filter { s in removedChats["\(agent.id)/\(s.id)"].map { $0 < asked } ?? true }
        let old = Dictionary(agent.allSessions.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let changed = list.filter { s in
            guard let o = old[s.id] else { return true }
            return o.message_count != s.message_count || o.activityDate != s.activityDate
        }
        if list != agent.allSessions { agent.allSessions = list }
        for s in changed where SessionClassifier.kind(of: s) == .conversation {
            guard let c = conversations["\(agent.id)/\(s.id)"], c.isLoaded else { continue }
            await c.sync()
            markSeenIfDisplayed(c)
        }
        await checkRemoteWork(agent, changed: changed)
        updateBadge()
    }

    /// The conversation is on screen, in the main window or one of its own.
    func isDisplayed(_ c: ConversationState) -> Bool {
        (mainWindowOpen && conversation(for: selection) === c) || windowChats.contains { $0 === c }
    }

    private var displayed: [ConversationState] {
        (mainWindowOpen ? [conversation(for: selection)].compactMap(\.self) : []) + windowChats
    }

    func windowOpened(_ c: ConversationState) { windowChats.append(c) }

    func windowClosed(_ c: ConversationState) {
        if let i = windowChats.firstIndex(where: { $0 === c }) { windowChats.remove(at: i) }
    }

    /// Archived or deleted from here.
    func wasRemoved(_ agent: AgentState, sessionID: String) -> Bool {
        // The list first: it's what views watch, and what changes when a chat goes.
        !agent.allSessions.contains { $0.id == sessionID } && removedChats["\(agent.id)/\(sessionID)"] != nil
    }

    /// What was open when Cohort last quit, if it's still there.
    var lastSelection: SidebarItem? {
        guard let data = defaults.data(forKey: "selection"), let item = try? JSONDecoder().decode(SidebarItem.self, from: data),
              let agent = agent(item.agentID) else { return nil }
        if case .session(_, let id) = item, !agent.allSessions.contains(where: { $0.id == id }) { return .agent(agent.id) }
        return item
    }

    // MARK: The sidebar

    var isSearching: Bool { !searchText.trimmingCharacters(in: .whitespaces).isEmpty }

    /// A bot's chats as the sidebar lists them.
    func sidebarChats(_ agent: AgentState) -> [HermesSession] {
        let all = showAutomatedRuns
            ? AgentState.pinnedFirst(agent.allSessions.sorted { ($0.activityDate ?? .distantPast) > ($1.activityDate ?? .distantPast) })
            : agent.listedConversations
        let q = searchText.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return all }
        return all.filter { Self.matches($0, q) }
    }

    private static func matches(_ s: HermesSession, _ q: String) -> Bool {
        (s.title ?? "").localizedCaseInsensitiveContains(q) || (s.preview ?? "").localizedCaseInsensitiveContains(q)
    }

    /// Step through the sidebar, from top to bottom and round again: the chats of bots that are open,
    /// and the bots that aren't.
    public func selectNextChat(_ by: Int) {
        let items = (pinnedAgents + otherAgents).flatMap { agent -> [SidebarItem] in
            guard expandedAgents.contains(agent.id) || isSearching else { return [.agent(agent.id)] }
            let chats = sidebarChats(agent).prefix(30).map { SidebarItem.session(agent: agent.id, id: $0.id) }
            return chats.isEmpty ? [.agent(agent.id)] : chats
        }
        guard !items.isEmpty else { return }
        if let i = selection.flatMap(items.firstIndex) {
            selection = items[(i + by + items.count) % items.count]
        } else {
            // On an open bot's own row: its first chat, or the one before it.
            let i = items.firstIndex { $0.agentID == selection?.agentID } ?? 0
            selection = items[by > 0 ? i : (i - 1 + items.count) % items.count]
        }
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
            let latest = agent.latest
            if agent.draft == nil, let held = agent.heldDraft {
                agent.draft = held
                agent.draftIsPlaceholder = false
                agent.heldDraft = nil
            }
            if let draft = agent.draft {
                guard agent.draftIsPlaceholder, draft.isDisposable, latest != nil else { return draft }
                agent.draft = nil
            }
            if let id = shownChats[agent.id], agent.allSessions.contains(where: { $0.id == id }) {
                return conversation(agent: agent, sessionID: id)
            }
            if let latest {
                if selection == item { shownChats[agent.id] = latest.id }
                return conversation(agent: agent, sessionID: latest.id)
            }
            return newDraft(for: agent, placeholder: true)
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
    private func newDraft(for agent: AgentState, placeholder: Bool = false) -> ConversationState {
        let c = ConversationState(agent: agent, sessionID: nil, app: self)
        agent.draft = c
        agent.draftIsPlaceholder = placeholder
        return c
    }

    public func startNewChat(in agent: AgentState? = nil) {
        guard let agent = agent ?? self.agent(selection?.agentID) ?? agents.first else { return }
        // A chat you've started typing in but not sent is the new chat.
        if let draft = agent.draft, draft.sessionID == nil, !draft.isDisposable {
            agent.draftIsPlaceholder = false
        } else {
            newDraft(for: agent)
        }
        selection = .agent(agent.id)
    }

    /// A new chat that starts with `text`, leaving whatever you were typing elsewhere alone. If the bot
    /// can't be reached, the text waits in the chat's message field.
    @discardableResult
    public func startChat(in agent: AgentState, sending text: String) -> ConversationState {
        if let draft = agent.draft, draft.sessionID == nil, !draft.isDisposable, !draft.isBusy { agent.heldDraft = draft }
        let chat = newDraft(for: agent)
        selection = .agent(agent.id)
        chat.draftText = text
        chat.send()
        return chat
    }

    /// A new chat with the same bot, holding what couldn't be sent in `c`.
    public func startNewChat(carrying c: ConversationState) {
        startNewChat(in: c.agent)
        guard let draft = c.agent.draft, draft !== c else { return }
        draft.takeOver(from: c)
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
            guard !settling.contains(key) else { remoteWork[key] = nil; continue }
            guard let latest = try? await agent.client.messages(sessionID: s.id, limit: 1).messages.last else { continue }
            let midTurn = latest.role == "tool"
                || (latest.role == "assistant" && !(latest.tool_calls ?? []).isEmpty)
                || (latest.role == "user" && latest.timelineEvent == nil && !Self.isRoutineDelivery(latest))
            remoteWork[key] = midTurn ? now : nil
            if !midTurn, latest.role == "assistant" || Self.isRoutineDelivery(latest), isUnread(agent, s) {
                notify(agent, sessionID: s.id, text: MessageWrapper.parse(latest.text).body)
            }
        }
        // Nothing new for two minutes: whatever it was has stopped.
        for (key, seen) in remoteWork where key.hasPrefix(agent.id.uuidString + "/") && now.timeIntervalSince(seen) > 120 {
            remoteWork[key] = nil
        }
    }

    func runStarted(_ run: PendingRun) {
        guard agent(run.agentID) != nil else { return }
        pendingRuns.removeAll { $0.runID == run.runID }
        pendingRuns.append(run)
        followedRuns.insert(run.runID)
        savePendingRuns()
        // A brand-new chat shows up in the sidebar (with its "working" dots) straight away.
        if let agent = agent(run.agentID) { Task { await poll(agent) } }
    }

    /// Cohort stopped following a run it couldn't see the end of. It's picked up again later.
    func runParked(_ runID: String) { followedRuns.remove(runID) }

    func runEnded(_ runID: String) {
        followedRuns.remove(runID)
        guard pendingRuns.contains(where: { $0.runID == runID }) else { return }
        pendingRuns.removeAll { $0.runID == runID }
        savePendingRuns()
    }

    private func savePendingRuns() {
        defaults.set(try? JSONEncoder().encode(pendingRuns), forKey: "pendingRuns")
    }

    /// Follow runs that were still going when Cohort quit. Runs of an agent that can't be reached
    /// right now wait until it connects.
    private func resumeRuns(of agent: AgentState) {
        for run in pendingRuns where run.agentID == agent.id && !followedRuns.contains(run.runID) {
            guard agent.server?.supportsRuns == true else {
                runEnded(run.runID)
                continue
            }
            if conversation(agent: agent, sessionID: run.sessionID).resume(run) { followedRuns.insert(run.runID) }
        }
    }

    /// Called when a turn finishes — refresh previews and promote the draft into the list.
    func turnFinished(_ c: ConversationState, replied: Bool = false) async {
        workingTurns[ObjectIdentifier(c)] = nil
        guard agent(c.agent.id) != nil else { return }   // logged out meanwhile
        let key = c.sessionID.map { "\(c.agent.id.uuidString)/\($0)" }
        if let key { settling.insert(key) }
        await refresh(c.agent)
        await c.sync()
        if let key { settling.remove(key) }
        if c.agent.draft === c, let id = c.sessionID, c.agent.conversations.contains(where: { $0.id == id }) {
            c.agent.draft = nil
            if selection == .agent(c.agent.id) { selection = .session(agent: c.agent.id, id: id) }
        }
        // Only what you can see counts as read: a reply that lands in another chat gets its dot.
        markSeenIfDisplayed(c)
        if replied, let id = c.sessionID, let reply = c.items.last(where: { $0.role == .assistant }) {
            notify(c.agent, sessionID: id, text: reply.text.isEmpty ? "Sent you something." : reply.text)
        }
        updateBadge()
    }

    private func forget(_ agent: AgentState, _ session: HermesSession) {
        removedChats["\(agent.id)/\(session.id)"] = .now
        agent.allSessions.removeAll { $0.id == session.id }
        if shownChats[agent.id] == session.id { shownChats[agent.id] = nil }
        if selection == .session(agent: agent.id, id: session.id) { selection = .agent(agent.id) }
        updateBadge()
    }

    private func attempt(_ what: String, _ work: () async throws -> Void) async {
        do {
            try await work()
        } catch {
            alert = AppAlert(title: what, message: (error as? HermesError)?.fullMessage ?? error.localizedDescription)
        }
    }

    /// Hide a chat on the server (kept and resumable — the non-destructive alternative to delete).
    public func archiveSession(_ agent: AgentState, _ session: HermesSession) async {
        await attempt("Couldn’t Archive the Chat") {
            try await agent.client.setArchived(session.id, true)
            forget(agent, session)
        }
    }

    public func deleteSession(_ agent: AgentState, _ session: HermesSession) async {
        await attempt("Couldn’t Delete the Chat") {
            try await agent.client.deleteSession(session.id)
            conversations["\(agent.id)/\(session.id)"] = nil
            if agent.draft?.sessionID == session.id { agent.draft = nil }
            forget(agent, session)
        }
    }

    public func renameSession(_ agent: AgentState, _ session: HermesSession, to title: String) async {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != session.title else { return }
        await attempt("Couldn’t Rename the Chat") {
            try await agent.client.renameSession(session.id, title: title)
            if let i = agent.allSessions.firstIndex(where: { $0.id == session.id }) { agent.allSessions[i].title = title }
        }
    }

    public func togglePin(_ agent: AgentState, _ session: HermesSession) async {
        let pin = session.pinned != true
        await attempt(pin ? "Couldn’t Pin the Chat" : "Couldn’t Unpin the Chat") {
            try await agent.client.setPinned(session.id, pin)
            if let i = agent.allSessions.firstIndex(where: { $0.id == session.id }) { agent.allSessions[i].pinned = pin }
        }
    }

    // MARK: Models, skills and tools

    func chosenModel(_ agent: AgentState, sessionID: String) -> ModelChoice? {
        defaults.data(forKey: "chatModel.\(agent.id)/\(sessionID)").flatMap { try? JSONDecoder().decode(ModelChoice.self, from: $0) }
    }

    func saveModel(_ choice: ModelChoice, _ agent: AgentState, sessionID: String) {
        defaults.set(try? JSONEncoder().encode(choice), forKey: "chatModel.\(agent.id)/\(sessionID)")
    }

    func takenBack(_ agent: AgentState, sessionID: String) -> [[Double]] {
        defaults.array(forKey: "takenBack.\(agent.id)/\(sessionID)") as? [[Double]] ?? []
    }

    func remember(takenBack cut: [Double], _ agent: AgentState, sessionID: String) {
        defaults.set(takenBack(agent, sessionID: sessionID) + [cut], forKey: "takenBack.\(agent.id)/\(sessionID)")
    }

    func loadModelOptions(_ agent: AgentState) async {
        guard agent.server?.canPickModel == true, agent.modelOptions == nil else { return }
        agent.modelOptions = try? await agent.client.modelOptions()
    }

    func loadSkills(_ agent: AgentState) async {
        guard agent.server?.canListSkills == true, agent.skills == nil || agent.toolsets == nil else { return }
        agent.skills = try? await agent.client.skills()
        agent.toolsets = try? await agent.client.toolsets()
    }

    /// Skills and plugins come and go, so look again now and then.
    func loadCommands(_ agent: AgentState) async {
        guard let server = agent.server else { return }
        guard server.gateway != nil else {
            if agent.commands == nil { agent.commands = [] }
            return
        }
        guard Date.now.timeIntervalSince(agent.commandsLoaded) > 60 else { return }
        agent.commandsLoaded = .now
        do {
            let found = try await agent.client.slashCommands()
            if found != agent.commands { agent.commands = found }
        } catch {
            agent.commandsLoaded = .distantPast
        }
    }

    /// Commands like /plan send a long prompt. Its bubble keeps saying what you typed, here on this Mac.
    func remember(sent text: String, as display: String) {
        var all = defaults.array(forKey: "sentAs") as? [[String]] ?? []
        all.append([Self.sentKey(text), display])
        defaults.set(Array(all.suffix(200)), forKey: "sentAs")
        sentAsCache = nil
    }

    func sentAs(_ text: String) -> String? {
        if sentAsCache == nil {
            sentAsCache = Dictionary((defaults.array(forKey: "sentAs") as? [[String]] ?? []).filter { $0.count == 2 }.map { ($0[0], $0[1]) },
                                     uniquingKeysWith: { _, new in new })
        }
        guard let known = sentAsCache, !known.isEmpty else { return nil }
        return known[Self.sentKey(text)]
    }

    private static func sentKey(_ text: String) -> String {
        let plain = text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(4_000)
        return SHA256.hash(data: Data(plain.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Notifications

    /// You're looking at this chat right now.
    private func isViewing(_ agent: AgentState, sessionID: String) -> Bool {
        guard isAppActive() else { return false }
        return displayed.contains { $0.agent === agent && $0.sessionID == sessionID }
    }

    private func notify(_ agent: AgentState, sessionID: String, text: String) {
        guard appearance.notifications, self.agent(agent.id) != nil, !isViewing(agent, sessionID: sessionID) else { return }
        let body = MessageContent.preview(text)
        notifier?.post(id: "\(agent.id)/\(sessionID)", title: agent.displayName,
                       body: appearance.hidePersonalInfo ? "New message" : String(body.prefix(240)),
                       selection: .session(agent: agent.id, id: sessionID))
    }

    /// The agent is waiting for an answer before it goes on.
    func promptAppeared(_ c: ConversationState, _ prompt: RunPrompt) {
        guard let id = c.sessionID else { return }
        notify(c.agent, sessionID: id, text: prompt.kind == .approval ? "Needs your approval: \(prompt.command ?? prompt.text)" : prompt.text)
    }

    func updateBadge() {
        guard let notifier else { return }
        notifier.setBadge(!appearance.notifications ? 0 : agents.reduce(0) { n, agent in
            n + agent.conversations.prefix(10).filter { isUnread(agent, $0) }.count
        })
    }

    // MARK: Routines

    public func showRoutines(_ agent: AgentState, job: String? = nil) {
        selection = .routines(agent: agent.id, job: job)
    }

    func refreshJobs(_ agent: AgentState) async {
        guard agent.server?.canListJobs == true else { return }
        if let jobs = try? await agent.client.listJobs() { agent.jobs = jobs; agent.jobsError = nil }
    }

    /// Create a routine, or change the parts of `job` that differ.
    func saveRoutine(_ agent: AgentState, _ job: HermesJob?, name: String, schedule: String, prompt: String, deliver: String) async throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines), schedule = schedule.trimmingCharacters(in: .whitespacesAndNewlines)
        let deliver = deliver.trimmingCharacters(in: .whitespacesAndNewlines)
        if let job {
            var changes: [String: String] = [:]
            if name != job.name { changes["name"] = name }
            // Unchanged schedules aren't sent: Hermes would restart an interval from now.
            if schedule != (job.scheduleExpression ?? job.scheduleDisplay) { changes["schedule"] = schedule }
            if prompt != job.prompt { changes["prompt"] = prompt }
            if !deliver.isEmpty, deliver != job.deliver ?? "local" { changes["deliver"] = deliver }
            if !changes.isEmpty { try await agent.client.updateJob(job.id, changes) }
        } else {
            try await agent.client.createJob(name: name, schedule: schedule, prompt: prompt, deliver: deliver.isEmpty ? "local" : deliver)
        }
        await refreshJobs(agent)
    }

    // MARK: New bots

    /// Agents that can create a profile on their server (any connected agent can run the CLI;
    /// prefer the primary profile).
    public var botHosts: [AgentState] {
        agents.filter { $0.connection == .connected && $0.server?.canBrowseHistory == true }
            .sorted { ($0.account.endpoint.profile == nil ? 0 : 1) < ($1.account.endpoint.profile == nil ? 0 : 1) }
    }

    /// Start setting up a bot and return as soon as the agent has been asked (a second or two).
    /// A gateway makes the bot itself, so there it's ready on return.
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
        guard host.account.signIn == nil else { return try await createGatewayBot(name, displayName: displayName, purpose: purpose, on: host) }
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

    /// A gateway makes the bot itself, in a few seconds.
    private func createGatewayBot(_ name: String, displayName: String, purpose: String, on host: AgentState) async throws {
        guard let signIn = host.account.signIn, let g = gateways[signIn.id] else { throw HermesError.signInExpired }
        if try await g.profiles().contains(where: { $0.name == name }) {
            throw HermesError.server(status: 409, message: "A bot called “\(name)” already exists on this server.", code: nil)
        }
        try await g.createProfile(name, from: host.account.endpoint.profile ?? ProfileDiscovery.defaultProfile,
                                  description: purpose.trimmingCharacters(in: .whitespacesAndNewlines))
        let endpoint = HermesEndpoint(baseURL: host.account.endpoint.baseURL, profile: name)
        dismissedProfiles.remove(dismissKey(endpoint))
        defaults.set(Array(dismissedProfiles), forKey: "dismissedProfiles")
        let agent = AgentState(account: AgentAccount(endpoint: endpoint, customName: displayName, signIn: signIn), connection: g)
        withAnimation(.smooth) { agents.append(agent) }
        persist()
        selection = .agent(agent.id)
        await connect(agent)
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
        // The bot that was asked to do it has moved to a gateway since: this one is there too.
        let signIn = host.account.signIn, g = signIn.flatMap { gateways[$0.id] }
        let endpoint = HermesEndpoint(baseURL: g == nil ? bot.baseURL : host.account.endpoint.baseURL, profile: bot.profile)
        dismissedProfiles.remove(dismissKey(endpoint))
        defaults.set(Array(dismissedProfiles), forKey: "dismissedProfiles")
        let made = signIn.flatMap { s in g.map { AgentState(account: AgentAccount(endpoint: endpoint, customName: bot.displayName, signIn: s), connection: $0) } }
        let known = agents.first { $0.account.endpoint == endpoint && ($0.account.signIn == nil) == (g == nil) }
        if known == nil, let made {
            agents.append(made)
            persist()
        }
        let agent = known ?? made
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

    /// Read it, if it's the chat on screen and you're there to see it.
    func markSeenIfDisplayed(_ c: ConversationState) {
        guard let id = c.sessionID, isAppActive(), isDisplayed(c) else { return }
        markSeen(c.agent, sessionID: id)
    }

    /// Cohort came to the front: whatever chat it shows is now being read.
    public func becameActive() {
        for c in displayed where c.isLoaded { markSeenIfDisplayed(c) }
    }

    func markSeen(_ agent: AgentState, sessionID: String) {
        let t = agent.allSessions.first(where: { $0.id == sessionID })?.activityDate?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
        seen["\(agent.id)/\(sessionID)"] = max(t, Date().timeIntervalSince1970)
        defaults.set(seen, forKey: "seenActivity")
        notifier?.clear(id: "\(agent.id)/\(sessionID)")
        updateBadge()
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
