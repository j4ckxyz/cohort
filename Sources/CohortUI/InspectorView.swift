import HermesKit
import SwiftUI

struct InspectorView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if let agent = model.agent(model.selection?.agentID) {
            AgentInspector(agent: agent)
        } else {
            ContentUnavailableView("No Selection", systemImage: "sidebar.right")
        }
    }
}

private struct AgentInspector: View {
    @Environment(AppModel.self) private var model
    let agent: AgentState

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                VStack(spacing: 8) {
                    AgentAvatar(agent: agent, size: 72, working: model.isWorking(agent))
                    Text(agent.displayName).font(.title3.weight(.semibold))
                    status
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }

            if agent.server != nil {
            Section("Routines") {
                if agent.server?.canListJobs == false {
                    Text("This Hermes version doesn’t expose scheduled jobs.").foregroundStyle(.secondary)
                } else if let e = agent.jobsError {
                    Text(e.errorDescription ?? "Couldn’t load routines.").foregroundStyle(.secondary)
                } else if agent.jobs.isEmpty {
                    Text("No scheduled routines").foregroundStyle(.secondary)
                } else {
                    // The next few to run; the full, searchable list opens in the main pane.
                    ForEach(agent.sortedJobs.prefix(5)) { job in
                        Button { model.showRoutines(agent, job: job.id) } label: {
                            RoutineRow(job: job, tint: agent.tint, lastRun: lastRun(of: job))
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        model.showRoutines(agent)
                    } label: {
                        HStack {
                            Text(agent.jobs.count > 5 ? "Show All \(agent.jobs.count) Routines" : "Open Routines")
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)
                        }
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.tint)
                }
            }

            if let session = model.conversation(for: model.selection)?.session, session.agentUsage {
                UsageSection(session: session)
            }

            if agent.server?.canListSkills == true { AbilitiesSection(agent: agent) }

            Section {
                LabeledContent("Recent hidden runs", value: "\(agent.automatedSessions.count)")
                Toggle("Show scheduled & sub-agent runs", isOn: $model.showAutomatedRuns)
            } header: {
                Text("Automated Sessions")
            } footer: {
                Text("Cron jobs and delegated sub-agents create their own sessions on the server. They’re hidden from the sidebar so only real conversations appear.")
                    .foregroundStyle(.secondary)
            }
            }

            Section("Server") {
                LabeledContent("Address") { HideableText(agent.account.endpoint.displayHost) }
                LabeledContent("Profile", value: agent.account.endpoint.profile ?? "default")
                if let s = agent.server {
                    LabeledContent("Hermes", value: s.version ?? "Unknown")
                    LabeledContent("Model ID", value: s.agentModelName)
                    if let signIn = agent.account.signIn, s.gateway != nil {
                        LabeledContent("Signed in as") { HideableText(signIn.username) }
                        LabeledContent("Connection", value: "Gateway")
                    } else {
                        LabeledContent("Connection", value: "API key")
                        LabeledContent("API Level", value: tierName(s.tier))
                    }
                }
                Button("Server Settings…") { SettingsWindowController.show(tab: .servers, model: model) }
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private var status: some View {
        switch agent.connection {
        case .connected: Label("Connected", systemImage: "circle.fill").foregroundStyle(.green).font(.caption)
        case .connecting: Label("Connecting…", systemImage: "circle.dotted").foregroundStyle(.secondary).font(.caption)
        case .failed where agent.needsKey:
            Label("Needs API key", systemImage: "lock.fill").foregroundStyle(.secondary).font(.caption)
        case .failed where agent.needsSignIn:
            Label("Signed out", systemImage: "lock.fill").foregroundStyle(.secondary).font(.caption)
        case .failed(let e): Label(e.errorDescription ?? "Offline", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.caption)
        case .idle: EmptyView()
        }
    }

    private func lastRun(of job: HermesJob) -> Date? {
        job.last_run_at?.date ?? agent.allSessions
            .filter { SessionClassifier.cronJobID(of: $0) == job.id }
            .compactMap(\.activityDate).max()
    }

    private func tierName(_ t: ServerInfo.Tier) -> String {
        switch t {
        case .full: "Full (streaming)"
        case .sessionsNoStreaming: "Sessions (no streaming)"
        case .chatOnly: "Chat only (legacy)"
        }
    }
}

private extension HermesSession {
    var agentUsage: Bool { (input_tokens ?? 0) + (output_tokens ?? 0) > 0 || cost != nil }
}

/// What the open chat has used so far.
private struct UsageSection: View {
    let session: HermesSession

    var body: some View {
        Section("This Chat") {
            if let model = session.model, !model.isEmpty { LabeledContent("Model", value: model) }
            row("Input", session.input_tokens)
            row("Output", session.output_tokens)
            row("Reasoning", session.reasoning_tokens)
            row("Cache read", session.cache_read_tokens)
            row("Cache written", session.cache_write_tokens)
            if let cost = session.cost {
                LabeledContent(cost.isEstimate ? "Estimated cost" : "Cost",
                               value: cost.usd.formatted(.currency(code: "USD").precision(.fractionLength(cost.usd < 1 ? 4 : 2))))
            }
        }
    }

    @ViewBuilder private func row(_ label: LocalizedStringKey, _ n: Int?) -> some View {
        if let n, n > 0 {
            LabeledContent(label) { Text("\(n.formatted(.number.notation(.compactName).precision(.fractionLength(0...1)))) tokens") }
                .help(n.formatted())
        }
    }
}

/// The skills and toolsets this bot has.
private struct AbilitiesSection: View {
    @Environment(AppModel.self) private var model
    let agent: AgentState

    var body: some View {
        Section("Abilities") {
            if agent.skills == nil && agent.toolsets == nil {
                Text("Not loaded").foregroundStyle(.secondary)
            }
            if let skills = agent.skills {
                DisclosureGroup {
                    ForEach(skills.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }) { skill in
                        entry(skill.name, skill.description)
                    }
                } label: { LabeledContent("Skills", value: skills.count.formatted()) }
            }
            if let toolsets = agent.toolsets {
                DisclosureGroup {
                    ForEach(toolsets.sorted { ($0.enabled ?? false ? 0 : 1, $0.name) < ($1.enabled ?? false ? 0 : 1, $1.name) }) { set in
                        entry(set.label ?? set.name, set.enabled == false ? "Off" : set.configured == false ? "Not set up" : set.description)
                            .foregroundStyle(set.enabled == false ? .secondary : .primary)
                            .help((set.tools ?? []).joined(separator: ", "))
                    }
                } label: { LabeledContent("Toolsets", value: "\(toolsets.filter { $0.enabled != false }.count) of \(toolsets.count)") }
            }
        }
        .task(id: agent.id) { await model.loadSkills(agent) }
    }

    private func entry(_ name: String, _ detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(name)
            if let detail, !detail.isEmpty { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(3) }
        }
    }
}

private struct RoutineRow: View {
    let job: HermesJob
    let tint: Color
    let lastRun: Date?

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            RoutineIcon(job: job, tint: tint, size: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(job.displayName).lineLimit(2)
                Text(job.isPaused ? String(localized: "Paused") : (job.friendlySchedule ?? ""))
                    .font(.caption).foregroundStyle(.secondary)
                if let next = job.next_run_at?.date, !job.isPaused, next > .now {
                    Text("Next \(next.formatted(.relative(presentation: .named)))")
                        .font(.caption2).foregroundStyle(.tertiary)
                } else if let lastRun {
                    Text("Last ran \(lastRun.formatted(.relative(presentation: .named)))")
                        .font(.caption2).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 0)
        }
        .contentShape(.rect)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows past runs")
    }
}
