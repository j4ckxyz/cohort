import AppKit
import HermesKit
import SwiftUI

/// Sign-in form, used both as the first-run screen and the "Add Agent" sheet.
struct ConnectForm: View {
    @Environment(AppModel.self) private var model
    var onDone: (() -> Void)?
    var isSheet = false

    @State private var address = ""
    @State private var profile = ""
    @State private var apiKey = ""
    @State private var busy = false
    @State private var error: HermesError?
    @FocusState private var focus: Field?

    enum Field { case address, profile, key }

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                TextField("Server", text: $address, prompt: Text("my-server.tailnet.ts.net:8642"))
                    .focused($focus, equals: .address)
                    .textContentType(.URL)
                    .autocorrectionDisabled()
                TextField("Profile", text: $profile, prompt: Text("default"))
                    .focused($focus, equals: .profile)
                    .autocorrectionDisabled()
                SecureField("API Key", text: $apiKey, prompt: Text("API_SERVER_KEY"))
                    .focused($focus, equals: .key)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Use the Hermes **API server** address (port 8642 by default), not the dashboard. Leave Profile empty for the default agent.")
                    if let error {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(error.errorDescription ?? "").fontWeight(.semibold)
                                if let r = error.recoverySuggestion { Text(r) }
                            }
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        }
                        .textSelection(.enabled)
                        .padding(.top, 4)
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .disabled(busy)
        .toolbar {
            if isSheet {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { onDone?() } }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(action: connect) {
                    if busy { ProgressView().controlSize(.small) } else { Text(isSheet ? "Add" : "Connect") }
                }
                .disabled(address.isEmpty || apiKey.isEmpty || busy)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { model.presentingHelp = true } label: { Image(systemName: "questionmark") }
                    .help("How to set up the Hermes API server")
            }
        }
        .onAppear {
            focus = .address
            if address.isEmpty, let last = model.agents.last { address = last.account.endpoint.baseURL.absoluteString }
        }
    }

    private func connect() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                _ = try await model.addAgent(address: address, profile: profile.isEmpty ? nil : profile, apiKey: apiKey)
                onDone?()
            } catch let e as HermesError {
                error = e
            } catch {
                self.error = .decoding(error.localizedDescription)
            }
        }
    }
}

/// First-run screen.
struct WelcomeView: View {
    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 96, height: 96)
                    .accessibilityHidden(true)
                Text("Welcome to Cohort").font(.largeTitle.weight(.semibold))
                Text("Chat with your Hermes agents.").font(.title3).foregroundStyle(.secondary)
            }
            .padding(.top, 48)
            .padding(.bottom, 12)
            ConnectFormButtons()
                .frame(width: 460)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }
}

/// The welcome screen has no toolbar of its own, so render the form with inline buttons.
private struct ConnectFormButtons: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ConnectFormInline()
            HStack {
                Button { model.presentingHelp = true } label: {
                    Label("Setup Help", systemImage: "questionmark.circle")
                }
                .buttonStyle(.link)
                Spacer()
            }
            .padding(.horizontal, 20)
        }
    }
}

private struct ConnectFormInline: View {
    @Environment(AppModel.self) private var model
    @State private var address = ""
    @State private var profile = ""
    @State private var apiKey = ""
    @State private var busy = false
    @State private var error: HermesError?

    var body: some View {
        Form {
            Section {
                TextField("Server", text: $address, prompt: Text("my-server.tailnet.ts.net:8642"))
                    .autocorrectionDisabled()
                TextField("Profile", text: $profile, prompt: Text("default"))
                    .autocorrectionDisabled()
                SecureField("API Key", text: $apiKey, prompt: Text("API_SERVER_KEY"))
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Use the Hermes **API server** address (port 8642 by default), not the dashboard. Leave Profile empty for the default agent.")
                        .foregroundStyle(.secondary)
                    if let error { ErrorCallout(error: error) }
                    HStack {
                        Spacer()
                        Button(action: connect) {
                            if busy { ProgressView().controlSize(.small).frame(width: 60) } else { Text("Connect").frame(width: 60) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                        .disabled(address.isEmpty || apiKey.isEmpty || busy)
                    }
                }
                .font(.callout)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .disabled(busy)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func connect() {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                _ = try await model.addAgent(address: address, profile: profile.isEmpty ? nil : profile, apiKey: apiKey)
            } catch let e as HermesError {
                error = e
            } catch {
                self.error = .decoding(error.localizedDescription)
            }
        }
    }
}

struct ErrorCallout: View {
    let error: HermesError

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(error.errorDescription ?? "").fontWeight(.semibold)
                if let r = error.recoverySuggestion { Text(r).foregroundStyle(.secondary) }
            }
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
        .textSelection(.enabled)
        .accessibilityElement(children: .combine)
    }
}

struct AddAgentSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ConnectForm(onDone: { dismiss() }, isSheet: true)
                .navigationTitle("Add Agent")
        }
        .frame(width: 480, height: 330)
    }
}

// MARK: - Help

public enum SetupHelp {
    /// Prompt the user can paste to their own Hermes agent so it configures the API server itself.
    public static let agentPrompt = """
    I want to connect the Cohort Mac app to you through the Hermes API server. Please set it up and report back:

    1. Make sure the API server is enabled: API_SERVER_ENABLED=true and a strong API_SERVER_KEY (at least 16 characters, e.g. from `openssl rand -hex 32`) in ~/.hermes/.env. If you change anything, restart the gateway.
    2. Confirm it is running: curl -s http://127.0.0.1:8642/health (tell me the port if it isn't 8642).
    3. Make it reachable from my Mac WITHOUT exposing it to the public internet. If Tailscale is installed, run:
       tailscale serve --bg --https=8642 http://127.0.0.1:8642
       Otherwise tell me the options (LAN bind with API_SERVER_HOST, SSH tunnel) and wait for my choice.
    4. Verify with: curl -s -H "Authorization: Bearer $API_SERVER_KEY" https://<this-machine>/v1/capabilities
    5. List every profile (bot). Each one only accepts the API_SERVER_KEY in its own ~/.hermes/profiles/<name>/.env, and new profiles have none. For each profile missing one, create a strong key there. Profile keys take effect immediately, so no restart is needed for this step.
    6. Reply with the server address to enter in Cohort, the profile names, and where I can read each key. Don't paste full keys into chat unless I ask.
    """
}

public struct HelpView: View {
    public init() {}
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text("Cohort talks to the **Hermes API server**, a separate listener from the web dashboard. It’s off by default and only accepts requests with an API key.")

                    VStack(alignment: .leading, spacing: 8) {
                        Text("You’ll need").font(.headline)
                        Label("The API server enabled, with **API_SERVER_KEY** set in ~/.hermes/.env", systemImage: "key")
                        Label("Its port (8642 by default) reachable from this Mac. Tailscale Serve keeps it private", systemImage: "network")
                        Label("For your other bots: each profile’s own key, from ~/.hermes/profiles/<name>/.env. Cohort finds the profiles for you and shows any that still need a key", systemImage: "person.2")
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Let your agent set it up").font(.headline)
                            Spacer()
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(SetupHelp.agentPrompt, forType: .string)
                                copied = true
                            } label: {
                                Label(copied ? "Copied" : "Copy Prompt", systemImage: copied ? "checkmark" : "doc.on.doc")
                            }
                        }
                        Text("Send this to your Hermes agent (in Discord, Telegram, the CLI…). It will enable the API server and tell you what to enter here.")
                            .foregroundStyle(.secondary)
                        Text(SetupHelp.agentPrompt)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.fill.quaternary, in: .rect(cornerRadius: 8))
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Common errors").font(.headline)
                        LabeledContent("“This is the Hermes dashboard”") { Text("You entered the dashboard address. Use the API server’s port instead.") }
                        LabeledContent("“API key was rejected”") { Text("Check API_SERVER_KEY. Named profiles don’t accept the default key. Each needs its own, and new profiles have none.") }
                        LabeledContent("“Incompatible Hermes version”") { Text("Run `hermes update` on the server.") }
                        LabeledContent("HTTP 502 from a proxy") { Text("Tailscale Serve or nginx is up, but the API server behind it isn’t running.") }
                    }
                    .font(.callout)
                }
                .padding(24)
            }
            .navigationTitle("Connecting to Hermes")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .frame(width: 600, height: 640)
    }
}
