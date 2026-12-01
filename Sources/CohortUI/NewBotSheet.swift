import HermesKit
import SwiftUI

/// Create a Hermes profile ("bot") without leaving Cohort: the primary agent runs
/// `hermes profile create --clone` in a visible chat, then Cohort connects to the new bot.
/// The sheet closes as soon as the agent has been asked; the bot shows in the sidebar as
/// "Setting up…" and appears for real once it's online. A gateway makes the bot itself, which takes
/// a few seconds.
public struct NewBotSheet: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var purpose = ""
    @State private var hostID: UUID?
    @State private var starting = false
    @State private var error: HermesError?
    @State private var task: Task<Void, Never>?

    public init(name: String = "") { _name = State(initialValue: name) }

    private var profileID: String { ProfileDiscovery.profileID(from: name) }
    private var host: AgentState? { model.botHosts.first { $0.id == hostID } ?? model.botHosts.first }
    private var canCreate: Bool { ProfileDiscovery.isValidProfileID(profileID) && host != nil && !starting }

    public var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 14) {
                        AgentAvatar(profile: profileID.isEmpty ? "new-bot" : profileID, size: 52)
                            .animation(.smooth, value: profileID)
                        VStack(alignment: .leading, spacing: 4) {
                            TextField("Name", text: $name, prompt: Text("Research Assistant"))
                                .font(.title3)
                                .onSubmit(create)
                            Text(profileID.isEmpty ? " " : "Profile: \(profileID)")
                                .font(.caption).foregroundStyle(.secondary).monospaced()
                        }
                    }
                    TextField("What it’s for", text: $purpose, prompt: Text("Optional, e.g. Reads new papers and summarises them"),
                              axis: .vertical)
                        .lineLimit(2...4)
                    if model.botHosts.count > 1 {
                        Picker("Create With", selection: $hostID) {
                            ForEach(model.botHosts) { agent in
                                Text("\(agent.displayName) · \(model.shown(agent.account.endpoint.displayHost))").tag(Optional(agent.id))
                            }
                        }
                    }
                } footer: {
                    Text(host?.account.signIn != nil
                         ? "Made on your Hermes server as a copy of \(host?.displayName ?? "your agent"): the same settings, skills and personality, but not its Discord or other chat connections."
                         : "\(host?.displayName ?? "Your agent") sets it up on your Hermes server with `hermes profile create --clone`. The new bot starts with the same settings, skills and personality, but not Discord or other chat connections. It takes a minute or two: carry on with anything else, and the bot appears in the sidebar when it’s ready.")
                        .foregroundStyle(.secondary)
                }

                if let error {
                    Section { ErrorCallout(error: error) }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("New Bot")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { task?.cancel(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if starting {
                        ProgressView().controlSize(.small)
                    } else {
                        Button("Create", action: create).disabled(!canCreate)
                    }
                }
            }
        }
        .frame(width: 500, height: 360)
        .onAppear { hostID = model.botHosts.first?.id }
    }

    private func create() {
        guard canCreate, let host else { return }
        error = nil
        starting = true
        task = Task {
            do {
                try await model.startCreatingBot(displayName: name.trimmingCharacters(in: .whitespaces), purpose: purpose, on: host)
                dismiss()
            } catch let e as HermesError {
                error = e
            } catch is CancellationError {
            } catch {
                self.error = .decoding(error.localizedDescription)
            }
            starting = false
        }
    }
}
