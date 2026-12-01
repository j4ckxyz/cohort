import AppKit
import HermesKit
import SwiftUI

/// What's typed into a sign-in form, and the attempt to use it.
@Observable
public final class ConnectAttempt {
    public enum Method: Hashable { case password, key }

    var method = Method.password
    var address = ""
    var username = ""
    var password = ""
    var profile = ""
    var apiKey = ""
    var busy = false
    var error: HermesError?

    var isReady: Bool {
        guard !busy, !address.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        return method == .password ? !username.isEmpty && !password.isEmpty : !apiKey.isEmpty
    }

    func connect(_ model: AppModel, done: @escaping () -> Void = {}) {
        guard isReady else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                switch method {
                case .password:
                    try await model.signIn(address: address, username: username.trimmingCharacters(in: .whitespaces), password: password)
                case .key: _ = try await model.addAgent(address: address, profile: profile.isEmpty ? nil : profile, apiKey: apiKey)
                }
                password = ""
                apiKey = ""
                done()
            } catch let e as HermesError {
                error = e
            } catch {
                self.error = .decoding(error.localizedDescription)
            }
        }
    }
}

/// The fields of a sign-in, shared by the first-run screen and the "Add Agent" sheet.
private struct ConnectFields: View {
    @Bindable var attempt: ConnectAttempt

    var body: some View {
        Picker("Sign In With", selection: $attempt.method) {
            Text("Username & Password").tag(ConnectAttempt.Method.password)
            Text("API Key").tag(ConnectAttempt.Method.key)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        switch attempt.method {
        case .password:
            TextField("Server", text: $attempt.address, prompt: Text("my-server.tailnet.ts.net"))
                .textContentType(.URL)
                .autocorrectionDisabled()
            TextField("Username", text: $attempt.username, prompt: Text("Required").foregroundStyle(.tertiary))
                .textContentType(.username)
                .autocorrectionDisabled()
            SecureField("Password", text: $attempt.password, prompt: Text("Required").foregroundStyle(.tertiary))
                .textContentType(.password)
        case .key:
            TextField("Server", text: $attempt.address, prompt: Text("my-server.tailnet.ts.net:8642"))
                .textContentType(.URL)
                .autocorrectionDisabled()
            TextField("Profile", text: $attempt.profile, prompt: Text("default"))
                .autocorrectionDisabled()
            SecureField("API Key", text: $attempt.apiKey, prompt: Text("API_SERVER_KEY"))
        }
    }

    @ViewBuilder static func note(for method: ConnectAttempt.Method) -> some View {
        switch method {
        case .password:
            Text("The address, username and password you use for Hermes in a browser. Cohort adds all your bots and doesn’t keep the password.")
        case .key:
            Text("The Hermes **API server** (port 8642 by default). Leave Profile empty for the default agent. With a key you can’t reply in chats from Discord or other apps.")
        }
    }
}

/// The "Add Agent" sheet's form.
struct ConnectForm: View {
    @Environment(AppModel.self) private var model
    var onDone: () -> Void
    @State var attempt = ConnectAttempt()

    var body: some View {
        Form {
            Section {
                ConnectFields(attempt: attempt)
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    ConnectFields.note(for: attempt.method).foregroundStyle(.secondary)
                    if let error = attempt.error { ErrorCallout(error: error) }
                }
                .font(.callout)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .disabled(attempt.busy)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel", action: onDone) }
            ToolbarItem(placement: .confirmationAction) {
                Button { attempt.connect(model, done: onDone) } label: {
                    if attempt.busy { ProgressView().controlSize(.small) } else { Text("Add") }
                }
                .disabled(!attempt.isReady)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { model.presentingHelp = true } label: { Image(systemName: "questionmark") }
                    .help("How to set up Hermes for Cohort")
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
    @State private var attempt = ConnectAttempt()

    var body: some View {
        Form {
            Section {
                ConnectFields(attempt: attempt)
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    ConnectFields.note(for: attempt.method).foregroundStyle(.secondary)
                    if let error = attempt.error { ErrorCallout(error: error) }
                    HStack {
                        Spacer()
                        Button { attempt.connect(model) } label: {
                            if attempt.busy { ProgressView().controlSize(.small).frame(width: 60) }
                            else { Text(attempt.method == .password ? "Sign In" : "Connect").frame(width: 60) }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .keyboardShortcut(.defaultAction)
                        .disabled(!attempt.isReady)
                    }
                }
                .font(.callout)
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .disabled(attempt.busy)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The gateway ended this Mac's session: enter the password again.
struct SignInAgainView: View {
    @Environment(AppModel.self) private var model
    let agent: AgentState

    var body: some View {
        VStack(spacing: 14) {
            AgentAvatar(agent: agent, size: 72)
            Text("Sign In Again").font(.title2.weight(.semibold))
            Text("\(model.shown(agent.account.endpoint.displayHost)) signed this Mac out. That happens after a month without use, or when its password or signing key changes. Your chats are safe on the server.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)
            SignInFields(agent: agent)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(agent.displayName)
        .navigationSubtitle("Signed Out")
    }
}

struct SignInFields: View {
    @Environment(AppModel.self) private var model
    let agent: AgentState
    var onDone: () -> Void = {}
    @State private var attempt = ConnectAttempt()

    var body: some View {
        VStack(spacing: 10) {
            TextField("Username", text: $attempt.username)
                .textContentType(.username)
                .autocorrectionDisabled()
            SecureField("Password", text: $attempt.password)
                .textContentType(.password)
                .onSubmit(connect)
            Button(action: connect) {
                if attempt.busy { ProgressView().controlSize(.small) } else { Text("Sign In") }
            }
            .buttonStyle(.borderedProminent)
            .disabled(!attempt.isReady)
            if let error = attempt.error { ErrorCallout(error: error).font(.callout) }
        }
        .textFieldStyle(.roundedBorder)
        .frame(width: 320)
        .disabled(attempt.busy)
        .onAppear {
            attempt.address = agent.account.endpoint.baseURL.absoluteString
            if attempt.username.isEmpty { attempt.username = agent.account.signIn?.username ?? "" }
        }
    }

    private func connect() { attempt.connect(model, done: onDone) }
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

/// The "Add Agent" form with something in it, for screenshots.
public struct ConnectPreview: View {
    @State private var attempt: ConnectAttempt

    public init(method: ConnectAttempt.Method = .password, error: HermesError? = nil) {
        let a = ConnectAttempt()
        a.method = method
        a.error = error
        if error != nil { (a.address, a.username, a.password) = ("my-server.tailnet.ts.net", "admin", "nope") }
        _attempt = State(initialValue: a)
    }

    public var body: some View {
        NavigationStack { ConnectForm(onDone: {}, attempt: attempt).navigationTitle("Add Agent") }
    }
}

struct AddAgentSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ConnectForm(onDone: { dismiss() })
                .navigationTitle("Add Agent")
        }
        .frame(width: 480, height: 380)
    }
}

// MARK: - Help

public enum SetupHelp {
    /// Prompt the user can paste to their own Hermes agent so it sets up the sign-in itself.
    public static let agentPrompt = """
    I want to connect the Cohort Mac app to you. It signs in to the Hermes gateway's web listener with a username and password, the same way a browser does. Please set it up and report back:

    1. Check what is already running: `curl -s http://127.0.0.1:9119/api/status` (try other ports if that isn't it). If "auth_required" is true and "auth_providers" includes "basic", the sign-in exists: skip to step 4.
    2. Otherwise set a username and password with `hermes dashboard password --username <name> --password-stdin`. Ask me to choose the password, or make a strong one and tell me where I can read it. Don't paste it into chat unless I ask.
    3. Restart what serves the web listener (`hermes gateway restart`, or the `hermes dashboard` / `hermes serve` service) so it loads the password. It needs a bind address other than 127.0.0.1 (for example --host with this machine's Tailscale IP), because Hermes only asks for a sign-in there.
    4. Make it reachable from my Mac WITHOUT exposing it to the public internet. If Tailscale is installed, use `tailscale serve --bg --https=443 http://<that address>:<port>`. Otherwise tell me the options (LAN address, SSH tunnel) and wait for my choice.
    5. Verify from that address: `curl -s https://<this-machine>/api/status` has "auth_required": true and "basic" in "auth_providers".
    6. Reply with the server address and username to enter in Cohort.

    If something else already uses one of these ports or addresses, or if a step would interrupt work in progress, ask me first.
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
                    Text("Cohort signs in to your Hermes server with the **username and password you use for Hermes in a browser**, and finds all your bots by itself.")

                    VStack(alignment: .leading, spacing: 8) {
                        Text("You’ll need").font(.headline)
                        Label("The address you open Hermes at, reachable from this Mac. Tailscale Serve keeps it private", systemImage: "network")
                        Label("A username and password. `hermes dashboard password` on the server sets them", systemImage: "person.badge.key")
                        Label("Hermes 0.23 or later", systemImage: "arrow.down.circle")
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
                        Text("Send this to your Hermes agent (in Discord, Telegram, the CLI…). It will set up the sign-in and tell you what to enter here.")
                            .foregroundStyle(.secondary)
                        Text(SetupHelp.agentPrompt)
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(.fill.quaternary, in: .rect(cornerRadius: 8))
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Using an API key instead").font(.headline)
                        Text("If your server has no sign-in, or runs an older Hermes, choose API Key and enter the address of the Hermes API server (port 8642 by default) and its API_SERVER_KEY, from ~/.hermes/.env. Every other bot has its own key, in ~/.hermes/profiles/<name>/.env. With a key you can read chats from Discord and other apps but not reply in them.")
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Common errors").font(.headline)
                        LabeledContent("“The username or password was rejected”") { Text("After about ten tries in a minute the server makes you wait, even with the right password.") }
                        LabeledContent("“This address takes an API key”") { Text("That’s the API server. Enter the address you open in a browser, or choose API Key.") }
                        LabeledContent("“This address takes a username and password”") { Text("Choose Username & Password, or use the API server’s port for a key.") }
                        LabeledContent("“API key was rejected”") { Text("Named profiles don’t accept the default key. Each needs its own, and new profiles have none.") }
                        LabeledContent("“Incompatible Hermes version”") { Text("Run `hermes update` on the server.") }
                        LabeledContent("HTTP 502 from a proxy") { Text("Tailscale Serve or nginx is up, but Hermes behind it isn’t running.") }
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
