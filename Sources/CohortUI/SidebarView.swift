import HermesKit
import SwiftUI
import UniformTypeIdentifiers

struct SidebarView: View {
    @Environment(AppModel.self) private var model
    @Environment(WindowState.self) private var window
    @Environment(\.openWindow) private var openWindow
    @FocusState private var searching: Bool
    @State private var renaming: AgentState?
    @State private var keyEditing: AgentState?
    @State private var avatarPicking: AgentState?
    @State private var removing: AgentState?
    /// How many chats each expanded agent shows before "Show More".
    @State private var limits: [UUID: Int] = [:]

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selection) {
            if !model.pinnedAgents.isEmpty {
                Section("Pinned") { ForEach(model.pinnedAgents) { rows(for: $0) } }
            }
            let servers = model.servers
            if servers.count < 2 {
                Section(model.pinnedAgents.isEmpty ? "Agents" : "All Agents") {
                    ForEach(model.pendingBots) { PendingBotRow(bot: $0) }
                    ForEach(model.otherAgents) { rows(for: $0) }
                }
            } else {
                if !model.pendingBots.isEmpty {
                    Section("New") { ForEach(model.pendingBots) { PendingBotRow(bot: $0) } }
                }
                // Every server has its own "Hermes", so say whose bots these are.
                ForEach(servers) { server in
                    let mine = model.otherAgents.filter { agent in server.agents.contains { $0.id == agent.id } }
                    if !mine.isEmpty {
                        Section {
                            ForEach(mine) { rows(for: $0) }
                        } header: {
                            HideableText(server.shortName, selectable: false)
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .contextMenu(forSelectionType: SidebarItem.self) { items in
            if let item = items.first { menu(for: item) }
        } primaryAction: { items in
            switch items.first {
            case .session?: if let item = items.first { openWindow(id: "chat", value: item) }
            case .agent(let id)?: toggle(id)
            default: break
            }
        }
        .onDeleteCommand(perform: selectedChat.map { chat in { window.deleting = chat } })
        .searchable(text: $model.searchText, placement: .sidebar, prompt: "Search")
        .searchFocused($searching)
        .onChange(of: window.finds) { searching = true }
        .safeAreaBar(edge: .bottom, spacing: 0) { footer }
        .navigationSplitViewColumnWidth(min: 240, ideal: 290, max: 400)
        .onChange(of: model.selection) { _, new in
            if case .session(let a, _) = new { model.expandedAgents.insert(a) }
        }
        .sheet(item: $renaming) { RenameSheet(agent: $0) }
        .sheet(item: $keyEditing) { KeySheet(agent: $0) }
        .fileImporter(isPresented: Binding(get: { avatarPicking != nil }, set: { if !$0 { avatarPicking = nil } }),
                      allowedContentTypes: [.image]) { result in
            if let agent = avatarPicking, case .success(let url) = result {
                let scoped = url.startAccessingSecurityScopedResource()
                model.setAvatar(agent, from: url)
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            avatarPicking = nil
        }
        .confirmationDialog(
            "Remove “\(removing?.displayName ?? "")” from Cohort?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            presenting: removing
        ) { agent in
            Button("Remove Agent", role: .destructive) { model.removeAgent(agent) }
        } message: { _ in
            Text("The agent and its chats stay on your Hermes server. Only this Mac forgets it.")
        }
    }

    private func toggle(_ id: UUID) {
        withAnimation(.snappy(duration: 0.25)) {
            if model.expandedAgents.contains(id) { model.expandedAgents.remove(id) } else { model.expandedAgents.insert(id) }
        }
    }

    private func chat(_ item: SidebarItem?) -> WindowState.ChatRef? {
        guard case .session(let a, let id)? = item, let agent = model.agent(a),
              let session = agent.allSessions.first(where: { $0.id == id }) else { return nil }
        return .init(agent: agent, session: session)
    }

    private var selectedChat: WindowState.ChatRef? { chat(model.selection) }

    @ViewBuilder
    private func menu(for item: SidebarItem) -> some View {
        if let chat = chat(item) {
            Button("Open in New Window") { openWindow(id: "chat", value: item) }
            Divider()
            Button(chat.session.pinned == true ? "Unpin Chat" : "Pin Chat") { Task { await model.togglePin(chat.agent, chat.session) } }
            Button("Rename Chat…") { window.renaming = chat }
            Divider()
            Button("Archive Chat") { Task { await model.archiveSession(chat.agent, chat.session) } }
            Button("Delete Chat…", role: .destructive) { window.deleting = chat }
        } else if case .agent(let id) = item, let agent = model.agent(id) {
            menu(for: agent)
        }
    }

    /// Agent row, then (when expanded) its chats as their own selectable rows. Built by hand rather
    /// than with DisclosureGroup so the chevron sits centred beside the avatar.
    @ViewBuilder
    private func rows(for agent: AgentState) -> some View {
        // Searching shows the chats it found, whether or not the bot is open.
        let isOpen = model.expandedAgents.contains(agent.id) || model.isSearching
        AgentRow(agent: agent, expanded: isOpen) { toggle(agent.id) }
        .tag(SidebarItem.agent(agent.id))

        if isOpen {
            let sessions = model.sidebarChats(agent)
            let limit = limits[agent.id] ?? 30
            ForEach(sessions.prefix(limit)) { session in
                SessionRow(agent: agent, session: session)
                    .padding(.leading, 22)
                    .tag(SidebarItem.session(agent: agent.id, id: session.id))
                    .swipeActions(edge: .trailing) {
                        Button("Delete", systemImage: "trash") { window.deleting = .init(agent: agent, session: session) }.tint(.red)
                        Button("Archive", systemImage: "archivebox") { Task { await model.archiveSession(agent, session) } }.tint(.indigo)
                    }
                    .swipeActions(edge: .leading) {
                        Button(session.pinned == true ? "Unpin" : "Pin", systemImage: session.pinned == true ? "pin.slash" : "pin") {
                            Task { await model.togglePin(agent, session) }
                        }
                        .tint(.orange)
                    }
            }
            if sessions.count > limit {
                Button {
                    withAnimation(.snappy) { limits[agent.id] = limit + 50 }
                } label: {
                    Label("Show \(min(50, sessions.count - limit)) More", systemImage: "ellipsis.circle")
                }
                .buttonStyle(.borderless)
                .font(.callout)
                .foregroundStyle(.secondary)
                .padding(.leading, 30)
            }
            if agent.server?.canBrowseHistory == false {
                Text("Chat history needs a newer Hermes").font(.caption).foregroundStyle(.secondary).padding(.leading, 30)
            }
        }
    }

    @ViewBuilder
    private func menu(for agent: AgentState) -> some View {
        Button("New Chat") { model.startNewChat(in: agent) }
        if agent.server?.canListJobs == true {
            Button("Routines") { model.showRoutines(agent) }
        }
        Divider()
        Button(agent.account.pinned ? "Unpin" : "Pin") { model.togglePin(agent) }
        Button("Rename…") { renaming = agent }
        Button("Choose Picture…") { avatarPicking = agent }
        if agent.customAvatar != nil { Button("Use Default Picture") { model.setAvatar(agent, from: nil) } }
        if agent.account.signIn != nil {
            Button("Sign In Again…") { keyEditing = agent }
        } else {
            Button(agent.needsKey ? "Add API Key…" : "Change API Key…") { keyEditing = agent }
        }
        Button("Reconnect") { Task { await model.connect(agent) } }
        Divider()
        Button("Remove Agent…", role: .destructive) { removing = agent }
    }

    private var footer: some View {
        HStack {
            Button {
                model.presentingNewBot = true
            } label: {
                Label("New Bot", systemImage: "plus.circle")
            }
            .buttonStyle(.borderless)
            .disabled(model.botHosts.isEmpty)
            .help("Create a new Hermes bot on your server")
            Spacer()
            ConnectionSummary()
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}

private struct ConnectionSummary: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let failed = model.agents.filter { $0.connection.error != nil && !$0.isLocked }.count
        let signedOut = model.agents.contains(where: \.needsSignIn)
        let locked = model.agents.filter(\.needsKey).count
        let connecting = model.agents.contains { $0.connection == .connecting }
        Group {
            if connecting {
                ProgressView().controlSize(.small)
            } else if signedOut {
                Label("Signed out", systemImage: "lock.fill")
                    .foregroundStyle(.orange)
                    .help("Select one of your bots to sign in again.")
            } else if failed > 0 {
                Label("\(failed) offline", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .help("\(failed) agent(s) couldn’t connect. Select one to see why.")
            } else if locked > 0 {
                Label("\(locked) need\(locked == 1 ? "s" : "") a key", systemImage: "lock.fill")
                    .foregroundStyle(.secondary)
                    .help("Some profiles on your server need their own API key before Cohort can open them.")
            }
        }
        .labelStyle(.titleAndIcon)
        .font(.caption)
    }
}

struct AgentRow: View {
    @Environment(AppModel.self) private var model
    let agent: AgentState
    var expanded = false
    var toggle: () -> Void = {}

    var body: some View {
        HStack(spacing: 8) {
            Button(action: toggle) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .frame(width: 14, height: 34)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(expanded ? "Hide chats" : "Show chats")
            AgentAvatar(agent: agent, size: 34, working: working)
                .saturation(agent.isLocked ? 0.2 : 1)
                .opacity(agent.isLocked ? 0.7 : 1)
                .overlay(alignment: .bottomTrailing) { statusDot }
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline) {
                    Text(agent.displayName).font(.body.weight(.medium)).lineLimit(1)
                    Spacer(minLength: 4)
                    Text(RelativeTime.short(agent.latest?.activityDate))
                        .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                HStack {
                    if working {
                        // Like "typing…" in Messages and WhatsApp.
                        Text("Working…").font(.callout).foregroundStyle(agent.tint).lineLimit(1)
                            .transition(.opacity)
                    } else {
                        Text(model.shown(subtitle)).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            .transition(.opacity)
                    }
                    Spacer(minLength: 0)
                    if model.agentHasUnread(agent) {
                        Circle().fill(.blue).frame(width: 9, height: 9)
                            .transition(.scale.combined(with: .opacity))
                            .accessibilityLabel("Unread messages")
                    }
                }
            }
        }
        .padding(.vertical, 4)
        .animation(.smooth, value: working)
        .accessibilityElement(children: .combine)
    }

    private var working: Bool { model.isWorking(agent) }

    private var subtitle: String {
        switch agent.connection {
        case .connecting where agent.server == nil: return String(localized: "Connecting…")
        case .failed where agent.needsKey: return String(localized: "Needs API key")
        case .failed where agent.needsSignIn: return String(localized: "Signed out")
        case .failed(let e): return e.errorDescription ?? "Offline"
        default:
            if let p = agent.latest?.preview?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
                let line = MessageContent.preview(p)
                if !line.isEmpty { return line }
            }
            return agent.latest?.title ?? String(localized: "No chats yet")
        }
    }

    @ViewBuilder private var statusDot: some View {
        if agent.isLocked {
            Image(systemName: "lock.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .gray)
                .font(.system(size: 13))
                .background(Circle().fill(.background).padding(-1))
                .offset(x: 2, y: 2)
        } else if agent.connection.error != nil {
            Image(systemName: "exclamationmark.circle.fill")
                .symbolRenderingMode(.palette)
                .foregroundStyle(.white, .orange)
                .font(.system(size: 12))
                .background(Circle().fill(.background).padding(-1))
                .offset(x: 2, y: 2)
        }
    }
}

struct SessionRow: View {
    @Environment(AppModel.self) private var model
    let agent: AgentState
    let session: HermesSession

    var body: some View {
        let kind = SessionClassifier.kind(of: session)
        let unread = model.isUnread(agent, session)
        HStack(spacing: 6) {
            // Fixed-width slot so titles stay aligned whether or not the dot shows.
            Circle().fill(.blue).frame(width: 7, height: 7)
                .opacity(unread ? 1 : 0)
                .frame(width: 8)
                .animation(.snappy, value: unread)
                .accessibilityHidden(!unread)
                .accessibilityLabel("Unread")
            if kind != .conversation || routineName != nil {
                Image(systemName: kind == .subagent ? "arrow.triangle.branch" : kind == .empty ? "circle.dashed" : "clock")
                    .foregroundStyle(.secondary)
                    .help(kind == .subagent ? "Sub-agent run" : kind == .empty ? "Empty session" : routineName != nil ? "Message from a routine" : "Scheduled run")
            }
            Text(model.shown(title)).lineLimit(1)
                .fontWeight(unread ? .semibold : .regular)
                .foregroundStyle(kind == .conversation ? .primary : .secondary)
            Spacer(minLength: 4)
            if session.pinned == true {
                Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.tertiary).accessibilityLabel("Pinned")
            }
            if model.isWorking(agent, session: session.id) {
                Image(systemName: "ellipsis")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(agent.tint)
                    .symbolEffect(.variableColor.iterative.dimInactiveLayers, options: .repeating)
                    .help("\(agent.displayName) is working on this")
                    .accessibilityLabel("Working")
            } else {
                Text(RelativeTime.short(session.activityDate)).font(.caption)
                    .foregroundStyle(unread ? AnyShapeStyle(.blue) : AnyShapeStyle(.tertiary)).monospacedDigit()
            }
        }
        .font(.callout)
    }

    /// A lone routine delivery reads "[Cron delivery: Name] …" — show the routine's name.
    private var routineName: String? { Self.routineName(of: session) }
    private var title: String { Self.title(of: session) }

    private static func routineName(of session: HermesSession) -> String? {
        guard let p = session.preview, case .cronDelivery(let job) = MessageWrapper.parse(p).kind else { return nil }
        return job
    }

    static func title(of session: HermesSession) -> String {
        if let t = session.title, !t.isEmpty { return t }
        if let name = routineName(of: session) { return name }
        if let p = session.preview, !p.isEmpty, case let line = MessageContent.preview(p), !line.isEmpty { return line }
        return String(localized: "Untitled Chat")
    }
}

/// A bot an agent is still setting up: busy mascot and "Setting up…" until it comes online.
private struct PendingBotRow: View {
    @Environment(AppModel.self) private var model
    let bot: PendingBot

    var body: some View {
        HStack(spacing: 8) {
            Color.clear.frame(width: 14)
            AgentAvatar(profile: bot.profile, size: 34, working: bot.failure == nil)
                .saturation(bot.failure == nil ? 1 : 0.3)
            VStack(alignment: .leading, spacing: 2) {
                Text(bot.displayName).font(.body.weight(.medium)).lineLimit(1)
                if let failure = bot.failure {
                    Text("Couldn’t set up").font(.callout).foregroundStyle(.orange).lineLimit(1)
                        .help(failure)
                } else {
                    Text("Setting up on \(host)…").font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            if bot.failure != nil {
                Button { model.dismissPendingBot(bot) } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }
        }
        .padding(.vertical, 4)
        .contentShape(.rect)
        .onTapGesture { model.showSetupChat(bot) }
        .contextMenu {
            Button("Open Setup Chat") { model.showSetupChat(bot) }
            Button(bot.failure == nil ? "Stop Watching" : "Dismiss") { model.dismissPendingBot(bot) }
        }
        .help(bot.failure ?? "Your agent is creating this bot on the server. It appears here when it’s ready — you can keep using Cohort, or quit it.")
        .transition(.opacity.combined(with: .move(edge: .top)))
    }

    private var host: String { model.agent(bot.hostID)?.displayName ?? "your server" }
}

private struct RenameSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let agent: AgentState
    @State private var name = ""

    var body: some View {
        Form {
            TextField("Name", text: $name, prompt: Text(AgentState.prettify(agent.account.endpoint.profile ?? "Hermes")))
        }
        .formStyle(.grouped)
        .frame(width: 360)
        .navigationTitle("Rename Agent")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Rename") { model.rename(agent, to: name); dismiss() } }
        }
        .onAppear { name = agent.account.customName ?? "" }
    }
}

struct RenameChatSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let agent: AgentState
    let session: HermesSession
    @State private var title = ""

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $title)
            } footer: {
                Text("The name changes on the server, so other apps see it too.").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 380)
        .navigationTitle("Rename Chat")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Rename") { Task { await model.renameSession(agent, session, to: title) }; dismiss() }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .onAppear { title = session.title ?? "" }
    }
}

struct KeySheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let agent: AgentState
    @State private var key = ""

    var body: some View {
        if agent.account.signIn != nil {
            VStack(spacing: 16) {
                Text("Sign in to \(model.shown(agent.account.endpoint.displayHost))").font(.headline)
                SignInFields(agent: agent) { dismiss() }
            }
            .padding(24)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        } else {
            keyForm
        }
    }

    private var keyForm: some View {
        Form {
            Section {
                SecureField("API Key", text: $key)
            } footer: {
                Text(agent.account.endpoint.profile == nil
                     ? "API_SERVER_KEY from ~/.hermes/.env on the server."
                     : "API_SERVER_KEY from ~/.hermes/profiles/\(agent.account.endpoint.profile!)/.env on the server.")
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420)
        .navigationTitle("Change API Key")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") { Task { await model.updateKey(agent, key: key) }; dismiss() }.disabled(key.isEmpty)
            }
        }
    }
}
