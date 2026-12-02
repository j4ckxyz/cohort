import HermesKit
import SwiftUI

/// All of an agent's routines (Hermes cron jobs) as a searchable grid, or one routine's history.
struct RoutinesView: View {
    let agent: AgentState
    let jobID: String?

    var body: some View {
        if let jobID, let job = agent.jobs.first(where: { $0.id == jobID }) {
            RoutineDetailView(agent: agent, job: job)
                .id(job.id)
        } else {
            RoutinesGrid(agent: agent)
        }
    }
}

// MARK: - Grid

private struct RoutinesGrid: View {
    @Environment(AppModel.self) private var model
    let agent: AgentState
    @State private var query = ""
    @State private var filter: Filter = .all
    @State private var creating = false

    enum Filter: String, CaseIterable, Identifiable {
        case all, active, paused
        var id: Self { self }
        var title: LocalizedStringKey {
            switch self { case .all: "All"; case .active: "Active"; case .paused: "Paused" }
        }
    }

    private var shown: [HermesJob] {
        agent.sortedJobs.filter { job in
            switch filter {
            case .all: break
            case .active: if job.isPaused { return false }
            case .paused: if !job.isPaused { return false }
            }
            let q = query.trimmingCharacters(in: .whitespaces)
            guard !q.isEmpty else { return true }
            return job.displayName.localizedCaseInsensitiveContains(q)
                || (job.prompt ?? "").localizedCaseInsensitiveContains(q)
                || (job.friendlySchedule ?? "").localizedCaseInsensitiveContains(q)
                || job.skills.contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 12) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search routines", text: $query)
                            .textFieldStyle(.plain)
                        if !query.isEmpty {
                            Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.plain).foregroundStyle(.secondary)
                                .accessibilityLabel("Clear search")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                    .frame(maxWidth: 360)
                    Picker("Show", selection: $filter) {
                        ForEach(Filter.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                    Text("\(shown.count) of \(agent.jobs.count)")
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                    Button { creating = true } label: { Label("New Routine", systemImage: "plus") }
                        .buttonStyle(.glass)
                }

                if agent.jobs.isEmpty {
                    ContentUnavailableView("No Routines", systemImage: "clock",
                                           description: Text("Ask \(agent.displayName) to remind you of something or check something on a schedule."))
                        .padding(.top, 60)
                } else if shown.isEmpty {
                    ContentUnavailableView.search(text: query).padding(.top, 60)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 230, maximum: 360), spacing: 12)], spacing: 12) {
                        ForEach(shown) { job in
                            Button { model.showRoutines(agent, job: job.id) } label: {
                                RoutineCard(job: job, tint: agent.tint)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .padding(20)
        }
        .navigationTitle("Routines")
        .navigationSubtitle(agent.displayName)
        .task { await model.refreshJobs(agent) }
        .sheet(isPresented: $creating) { RoutineEditor(agent: agent, job: nil) }
    }
}

/// Create a routine, or change one.
struct RoutineEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let agent: AgentState
    let job: HermesJob?
    @State private var name = ""
    @State private var schedule = ""
    @State private var prompt = ""
    @State private var deliver = "local"
    @State private var saving = false
    @State private var error: String?

    static let maxPrompt = 5_000, maxName = 200

    var body: some View {
        Form {
            Section {
                TextField("Name", text: $name)
                TextField("Schedule", text: $schedule, prompt: Text("every 2h, 30m, or 0 9 * * 1-5"))
            } footer: {
                Text("“every 30m” repeats, “30m” runs once half an hour from now, and “0 9 * * *” (cron) runs daily at 9:00 server time.")
                    .foregroundStyle(.secondary)
            }
            Section("Instructions") {
                TextField("Instructions", text: $prompt, prompt: Text("What should \(agent.displayName) do each time?"), axis: .vertical)
                    .labelsHidden()
                    .lineLimit(5...12)
                if prompt.unicodeScalars.count > Self.maxPrompt {
                    Text("\(prompt.unicodeScalars.count.formatted()) of \(Self.maxPrompt.formatted()) characters. Hermes doesn’t accept more.").foregroundStyle(.orange)
                }
            }
            Section {
                TextField("Send results to", text: $deliver, prompt: Text("local"))
            } footer: {
                Text("“local” keeps them on the server, where they show under Past Runs. A platform such as “discord” or “telegram” messages you there.")
                    .foregroundStyle(.secondary)
            }
            if let error { Text(model.shown(error)).foregroundStyle(.orange) }
        }
        .formStyle(.grouped)
        .frame(width: 480)
        .navigationTitle(job == nil ? "New Routine" : "Edit Routine")
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            ToolbarItem(placement: .confirmationAction) {
                Button(job == nil ? "Create" : "Save", action: save).disabled(!isValid || saving)
            }
        }
        .onAppear {
            guard let job else { return }
            name = job.name ?? ""
            schedule = job.scheduleExpression ?? job.scheduleDisplay ?? ""
            prompt = job.prompt ?? ""
            deliver = job.deliver ?? "local"
        }
    }

    private var isValid: Bool {
        let n = name.trimmingCharacters(in: .whitespaces)
        return !n.isEmpty && n.unicodeScalars.count <= Self.maxName && prompt.unicodeScalars.count <= Self.maxPrompt
            && !schedule.trimmingCharacters(in: .whitespaces).isEmpty
            && !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func save() {
        saving = true
        error = nil
        Task {
            do {
                try await model.saveRoutine(agent, job, name: name, schedule: schedule, prompt: prompt, deliver: deliver)
                dismiss()
            } catch {
                self.error = (error as? HermesError)?.fullMessage ?? error.localizedDescription
            }
            saving = false
        }
    }
}

private struct RoutineCard: View {
    let job: HermesJob
    let tint: Color
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                RoutineIcon(job: job, tint: tint, size: 30)
                Text(job.displayName)
                    .font(.headline)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(job.isPaused ? String(localized: "Paused") : (job.friendlySchedule ?? ""))
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                if job.lastRunFailed {
                    Label("Last run failed", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else if let next = job.next_run_at?.date, !job.isPaused, next > .now {
                    Label("Next \(next.formatted(.relative(presentation: .named)))", systemImage: "arrow.clockwise")
                } else if let last = job.last_run_at?.date {
                    Label("Ran \(last.formatted(.relative(presentation: .named)))", systemImage: "checkmark")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 128, alignment: .topLeading)
        .background(.fill.quaternary, in: .rect(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(hovering ? AnyShapeStyle(tint.opacity(0.6)) : AnyShapeStyle(.separator), lineWidth: hovering ? 1.5 : 0.5)
        }
        .scaleEffect(hovering ? 1.015 : 1)
        .animation(.snappy(duration: 0.18), value: hovering)
        .onHover { hovering = $0 }
        .contentShape(.rect(cornerRadius: 14))
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows past runs")
    }
}

struct RoutineIcon: View {
    let job: HermesJob
    let tint: Color
    var size: CGFloat = 22

    var body: some View {
        GlassSymbol(systemName: job.isPaused ? "pause.fill" : (job.lastRunFailed ? "exclamationmark" : "clock.fill"),
                    tint: job.isPaused ? .gray : (job.lastRunFailed ? .orange : tint),
                    size: size)
    }
}

// MARK: - Detail

private struct RoutineDetailView: View {
    @Environment(AppModel.self) private var model
    let agent: AgentState
    let job: HermesJob
    @State private var runs: [HermesSession] = []
    @State private var transcripts: [String: [ChatItem]] = [:]
    @State private var shownRuns = 8
    @State private var loading = true
    @State private var loadError: String?
    @State private var confirmingRun = false
    @State private var editing = false
    @State private var confirmingDelete = false
    @State private var actionError: String?
    @State private var working = false

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                header
                if let actionError {
                    Banner(text: actionError, systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }
                if job.lastRunFailed, let err = job.last_error, !err.isEmpty {
                    Banner(text: "Last run failed: \(model.shown(err))", systemImage: "exclamationmark.triangle.fill", tint: .orange)
                }
                if let prompt = job.prompt, !prompt.isEmpty {
                    DisclosureGroup {
                        Text(model.shown(prompt))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(.fill.quaternary, in: .rect(cornerRadius: 10))
                            .padding(.top, 6)
                    } label: {
                        Label("Instructions", systemImage: "text.alignleft").font(.headline)
                    }
                }

                Text("Past Runs").font(.title3.weight(.semibold)).padding(.top, 8)
                if loading {
                    ProgressView().frame(maxWidth: .infinity).padding(.vertical, 30)
                } else if let loadError {
                    Text(loadError).foregroundStyle(.secondary)
                } else if runs.isEmpty {
                    Text((job.runCount ?? 0) > 0
                         ? "No recent transcripts. This routine has run \((job.runCount ?? 0).formatted()) times, but runs that end quietly (nothing to report) aren’t saved as chats."
                         : "No runs yet.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(runs.prefix(shownRuns)) { run in
                        RunSection(run: run, items: transcripts[run.id], agent: agent)
                    }
                    if runs.count > shownRuns {
                        Button("Show Older Runs") {
                            shownRuns += 8
                            Task { await loadTranscripts() }
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: 820)
            .frame(maxWidth: .infinity)
        }
        .navigationTitle(job.displayName)
        .navigationSubtitle(agent.displayName)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button { model.showRoutines(agent) } label: { Label("All Routines", systemImage: "chevron.left") }
                    .help("Back to all routines")
            }
        }
        .confirmationDialog("Run “\(job.displayName)” now?", isPresented: $confirmingRun) {
            Button("Run Now") { perform { try await agent.client.runJob(job.id) } }
        } message: {
            Text("It runs on your Hermes server right away and may message you, as it does on schedule.")
        }
        .sheet(isPresented: $editing) { RoutineEditor(agent: agent, job: job) }
        .confirmationDialog("Delete “\(job.displayName)”?", isPresented: $confirmingDelete) {
            Button("Delete Routine", role: .destructive) {
                perform {
                    try await agent.client.deleteJob(job.id)
                    model.showRoutines(agent)
                }
            }
        } message: {
            Text("It’s removed from your Hermes server and won’t run again. You can’t undo this. Pausing keeps it.")
        }
        .task { await loadRuns() }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 14) {
            RoutineIcon(job: job, tint: agent.tint, size: 48)
            VStack(alignment: .leading, spacing: 6) {
                Text(job.displayName).font(.title2.weight(.semibold)).textSelection(.enabled)
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 4) {
                    row("Schedule", job.friendlySchedule ?? "—")
                    row("Status", job.isPaused ? String(localized: "Paused") : String(localized: "Active"))
                    if let next = job.next_run_at?.date, !job.isPaused {
                        row("Next run", next.formatted(date: .abbreviated, time: .shortened))
                    }
                    if let last = job.last_run_at?.date {
                        row("Last run", last.formatted(.relative(presentation: .named)))
                    }
                    if let d = job.deliveryDescription { row("Sends to", d) }
                    if let n = job.runCount, n > 0 { row("Runs", n.formatted()) }
                    if !job.skills.isEmpty { row("Skills", job.skills.joined(separator: ", ")) }
                }
                .font(.callout)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 8) {
                Button { confirmingRun = true } label: { Label("Run Now", systemImage: "play.fill") }
                    .buttonStyle(.glassProminent)
                Button {
                    perform { job.isPaused ? try await agent.client.resumeJob(job.id) : try await agent.client.pauseJob(job.id) }
                } label: {
                    Label(job.isPaused ? "Resume" : "Pause", systemImage: job.isPaused ? "play.circle" : "pause.circle")
                }
                .buttonStyle(.glass)
                Button { editing = true } label: { Label("Edit…", systemImage: "pencil") }
                    .buttonStyle(.glass)
                Button(role: .destructive) { confirmingDelete = true } label: { Label("Delete…", systemImage: "trash") }
                    .buttonStyle(.glass)
            }
            .disabled(working)
        }
    }

    private func row(_ label: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private func perform(_ action: @escaping () async throws -> Void) {
        working = true
        actionError = nil
        Task {
            do {
                try await action()
                await model.refreshJobs(agent)
            } catch let e as HermesError {
                actionError = e.fullMessage
            } catch {
                actionError = error.localizedDescription
            }
            working = false
        }
    }

    private func loadRuns() async {
        loading = true
        do {
            // Read a page at a time, so a run that starts meanwhile comes twice.
            var seen = Set<String>()
            runs = try await agent.client.routineRuns(of: job).filter { seen.insert($0.id).inserted }
            loadError = nil
        } catch let e as HermesError {
            loadError = e.fullMessage
        } catch {
            loadError = error.localizedDescription
        }
        loading = false
        await loadTranscripts()
    }

    /// Each run's transcript, minus the routine's own prompt (identical every time).
    private func loadTranscripts() async {
        let needed = runs.prefix(shownRuns).filter { transcripts[$0.id] == nil && ($0.message_count ?? 1) > 0 }
        await withTaskGroup(of: (String, [HermesMessage]).self) { group in
            for run in needed {
                group.addTask { [client = agent.client] in
                    let page = try? await client.messages(sessionID: run.id, limit: 60)
                    return (run.id, page?.messages ?? [])
                }
            }
            for await (id, messages) in group {
                transcripts[id] = ConversationState.items(from: messages).filter { $0.role == .assistant }
            }
        }
    }
}

private struct RunSection: View {
    let run: HermesSession
    let items: [ChatItem]?
    let agent: AgentState

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(stamp).font(.caption).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
            if (run.message_count ?? 0) == 0 {
                Text("Ran quietly — nothing to report.")
                    .font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            } else if let items {
                if items.isEmpty {
                    Text("No reply recorded.").font(.callout).foregroundStyle(.secondary).frame(maxWidth: .infinity)
                }
                ForEach(items) { MessageRow(item: $0, agent: agent) }
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 6)
    }

    private var stamp: String {
        guard let d = run.activityDate else { return run.title ?? "" }
        let cal = Calendar.current
        if cal.isDateInToday(d) { return String(localized: "Today \(d.formatted(date: .omitted, time: .shortened))") }
        if cal.isDateInYesterday(d) { return String(localized: "Yesterday \(d.formatted(date: .omitted, time: .shortened))") }
        return d.formatted(.dateTime.weekday(.wide).month().day().hour().minute())
    }
}

/// The routine editor on its own, for headless snapshots.
public struct RoutineEditorPreview: View {
    let agent: AgentState
    public init(agent: AgentState) { self.agent = agent }
    public var body: some View { RoutineEditor(agent: agent, job: agent.jobs.first) }
}
