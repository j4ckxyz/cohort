import HermesKit
import SwiftUI

/// Settings ▸ Servers: what you're connected to, how it's doing, and logging in and out.
struct ServersSettingsPane: View {
    @Environment(AppModel.self) private var model
    @State private var adding = false
    @State private var leaving: HermesServer?
    @State private var removing: AgentState?
    @State private var signingIn: AgentState?

    var body: some View {
        Form {
            if model.servers.isEmpty {
                Section {
                    ContentUnavailableView("No Servers", systemImage: "server.rack",
                                           description: Text("Add the Hermes server your bots run on."))
                        .frame(maxWidth: .infinity)
                }
            }
            ForEach(model.servers) { server in
                ServerSection(server: server, signIn: { signingIn = $0 }, remove: { removing = $0 }, leave: { leaving = server })
            }
            Section {
            } footer: {
                HStack {
                    Spacer()
                    Button("Add Server…") { adding = true }
                        .controlSize(.regular)
                }
            }
        }
        .settingsPane()
        .task {
            while !Task.isCancelled {
                await model.refreshServerStatus()
                try? await Task.sleep(for: .seconds(15))
            }
        }
        // A server added while the pane is open.
        .onChange(of: model.servers.map(\.id)) { Task { await model.refreshServerStatus() } }
        .sheet(isPresented: $adding) { AddServerSheet() }
        .sheet(item: $signingIn) { KeySheet(agent: $0) }
        .confirmationDialog(leaveTitle, isPresented: Binding(get: { leaving != nil }, set: { if !$0 { leaving = nil } }),
                            presenting: leaving) { server in
            Button(server.signIn == nil ? "Remove Server" : "Log Out", role: .destructive) { model.logOut(of: server) }
        } message: { server in
            Text("Your bots and chats stay on the server. This Mac forgets \(server.signIn == nil ? "the API keys" : "the sign-in"), and any names and pictures you gave its bots here.")
        }
        .confirmationDialog("Remove “\(removing?.displayName ?? "")” from Cohort?",
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { agent in
            Button("Remove", role: .destructive) { model.removeAgent(agent) }
        } message: { agent in
            Text(model.servers.first { $0.id == HermesServer.id(of: agent.account) }?.agents.count == 1
                 ? "It’s the last bot from this server, so you’ll be logged out too. The bot and its chats stay on your Hermes server."
                 : "The bot and its chats stay on your Hermes server.")
        }
    }

    private var leaveTitle: String {
        guard let leaving else { return "" }
        let host = model.shown(leaving.host)
        return leaving.signIn == nil ? "Remove “\(host)” from Cohort?" : "Log out of “\(host)”?"
    }
}

private struct ServerSection: View {
    @Environment(AppModel.self) private var model
    let server: HermesServer
    let signIn: (AgentState) -> Void
    let remove: (AgentState) -> Void
    let leave: () -> Void

    @State private var showsBots = false

    /// They're all on one Hermes, so any bot's answer will do.
    private var info: ServerInfo? { server.agents.lazy.compactMap(\.server).first }
    private var connected: Bool { server.status == .connected }

    var body: some View {
        let status = model.status(of: server)
        Section {
            HStack(spacing: 12) {
                GlassSymbol(systemName: "server.rack", tint: .indigo, size: 36, squircle: true)
                VStack(alignment: .leading, spacing: 2) {
                    HideableText(server.host).font(.headline)
                    statusLine
                }
                Spacer()
                switch server.status {
                case .signedOut:
                    if let agent = server.agents.first(where: \.needsSignIn) { Button("Sign In…") { signIn(agent) } }
                case .needsKey:
                    if let agent = server.agents.first(where: \.needsKey) { Button("Add API Key…") { signIn(agent) } }
                case .offline:
                    Button("Try Again") { Task { for agent in server.agents { await model.connect(agent) } } }
                case .connected, .connecting: EmptyView()
                }
            }
            .padding(.vertical, 2)

            LabeledContent("Hermes version", value: version(status))
            if let signIn = server.signIn {
                LabeledContent("Signed in as") { HideableText(signIn.username) }
                LabeledContent("Sign-in method", value: "Username and password")
            } else {
                LabeledContent("Sign-in method", value: "API key")
            }
            if let through { LabeledContent("Connected to", value: through) }
            if info != nil {
                LabeledContent("Chats", value: server.agents.reduce(0) { $0 + $1.conversations.count }, format: .number)
                LabeledContent("Routines", value: routines)
            }
            if let status, status.isRunning == false, connected {
                LabeledContent("Messaging gateway") {
                    Label("Not running", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            } else if let total = status?.platforms, total > 0 {
                LabeledContent("Messaging apps", value: "\(status?.connectedPlatforms ?? 0) of \(total) connected")
            }
            Button { withAnimation { showsBots.toggle() } } label: {
                LabeledContent {
                    Text(server.agents.count, format: .number)
                } label: {
                    HStack(spacing: 6) {
                        Text("Bots")
                        Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .rotationEffect(.degrees(showsBots ? 90 : 0))
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityValue("\(server.agents.count), \(showsBots ? String(localized: "expanded") : String(localized: "collapsed"))")
            if showsBots {
                ForEach(server.agents) { bot($0) }
                let hidden = model.hiddenBots(on: server)
                if hidden > 0, connected {
                    LabeledContent("^[\(hidden) removed bot](inflect: true)") {
                        Button("Show Again") { Task { await model.restoreHiddenBots(on: server) } }
                    }
                }
            }

            HStack {
                Spacer()
                Button(server.signIn == nil ? "Remove Server…" : "Log Out…", role: .destructive, action: leave)
                    .controlSize(.regular)
            }
        }
    }

    @ViewBuilder private var statusLine: some View {
        switch server.status {
        case .connected:
            Label { Text("Connected") } icon: { Image(systemName: "circle.fill").font(.system(size: 8)).foregroundStyle(.green) }
                .labelStyle(StatusLabelStyle())
        case .connecting: Text("Connecting…").statusText()
        case .signedOut: Text("Session ended. Sign in again.").statusText()
        case .needsKey: Text("Needs an API key").statusText()
        case .offline(let e):
            Text(model.shown(e.errorDescription ?? "Offline")).statusText(.orange)
        }
    }

    private func version(_ status: GatewayStatus?) -> String {
        guard let version = status?.version ?? info?.version else { return "Unknown" }
        return status?.releaseDate.map { "\(version) (\($0))" } ?? version
    }

    private var through: String? {
        guard let info else { return nil }
        return switch info.gateway {
        case .webapp: "Hermes Webapp"
        case .standalone: "Hermes dashboard"
        case nil: "Hermes API server"
        }
    }

    private var routines: String {
        let jobs = server.agents.flatMap(\.jobs)
        let paused = jobs.count(where: \.isPaused)
        return paused == 0 ? "\(jobs.count)" : "\(jobs.count) (\(paused) paused)"
    }

    private func bot(_ agent: AgentState) -> some View {
        HStack(spacing: 10) {
            AgentAvatar(agent: agent, size: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(agent.displayName)
                Text(agent.account.endpoint.profile ?? "default").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if agent.needsKey {
                Button("Add API Key…") { signIn(agent) }
            } else if !agent.isLocked, agent.connection.error != nil {
                Label("Offline", systemImage: "exclamationmark.triangle.fill").font(.subheadline).foregroundStyle(.orange)
            }
            Button(role: .destructive) { remove(agent) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless)
                .help("Remove from Cohort")
                .accessibilityLabel("Remove \(agent.displayName)")
        }
    }
}

private struct StatusLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 5) {
            configuration.icon
            configuration.title.statusText()
        }
    }
}

private extension View {
    func statusText(_ color: Color = .secondary) -> some View { font(.subheadline).foregroundStyle(color) }
}
