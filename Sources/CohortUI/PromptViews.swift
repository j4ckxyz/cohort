import HermesKit
import SwiftUI

/// Something the agent is waiting for: approve a command, or answer a question.
struct PromptCard: View {
    @Environment(AppModel.self) private var model
    let conversation: ConversationState
    let prompt: RunPrompt
    @State private var reply = ""
    @State private var picked: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(prompt.kind == .approval ? "\(conversation.agent.displayName) wants your approval"
                                              : "\(conversation.agent.displayName) has a question")
                    .font(.callout.weight(.semibold))
            } icon: {
                Image(systemName: prompt.kind == .approval ? "hand.raised.fill" : "questionmark.bubble.fill")
                    .foregroundStyle(prompt.kind == .approval ? AnyShapeStyle(.orange) : AnyShapeStyle(conversation.agent.tint))
            }
            scrollingIfLong { promptText }
            if let command = prompt.command {
                scrollingIfLong { commandText(command) }
                .background(.fill.tertiary, in: .rect(cornerRadius: 8))
            }
            switch prompt.kind {
            case .approval: approvalButtons
            case .clarify: answerControls
            }
        }
        .disabled(conversation.answering.contains(prompt.id))
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(prompt.kind == .approval ? "Approval request" : "Question from \(conversation.agent.displayName)")
    }

    /// All of it can be read before answering. Asking for its full height instead would push the window's contents off screen.
    private func scrollingIfLong(@ViewBuilder _ content: () -> some View) -> some View {
        CappedHeight(limit: 140) {
            ViewThatFits(in: .vertical) {
                content()
                ScrollView { content() }
            }
        }
    }

    private var promptText: some View {
        Text(model.shown(prompt.text)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func commandText(_ command: String) -> some View {
        Text(model.shown(command))
            .font(.system(.callout, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
    }

    /// Nothing here answers to Return: it's too easy to press while typing.
    private var approvalButtons: some View {
        HStack {
            ForEach(prompt.choices, id: \.self) { choice in
                if choice == "deny" {
                    Button("Deny", role: .destructive) { conversation.answer(prompt, with: choice) }.buttonStyle(.bordered)
                } else if choice == "once" {
                    Button("Allow Once") { conversation.answer(prompt, with: choice) }.buttonStyle(.borderedProminent)
                } else {
                    Button(choice == "session" ? "Allow in This Chat" : choice == "always" ? "Always Allow" : ConversationState.toolLabel(choice)) {
                        conversation.answer(prompt, with: choice)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .controlSize(.small)
    }

    @ViewBuilder private var answerControls: some View {
        if !prompt.choices.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(prompt.choices, id: \.self) { choice in
                    if prompt.multiSelect {
                        Toggle(model.shown(choice), isOn: Binding(get: { picked.contains(choice) },
                                                                  set: { if $0 { picked.insert(choice) } else { picked.remove(choice) } }))
                    } else {
                        Button(model.shown(choice)) { conversation.answer(prompt, with: choice) }.buttonStyle(.bordered)
                    }
                }
            }
        }
        HStack {
            TextField(prompt.choices.isEmpty ? "Your answer" : "Or write your own answer", text: $reply)
                .textFieldStyle(.roundedBorder)
                .onSubmit(submit)
            Button("Answer", action: submit).buttonStyle(.borderedProminent).disabled(answer.isEmpty)
            Button("Skip") { conversation.answer(prompt, with: "") }
                .help("Let the agent decide for itself")
        }
        .controlSize(.small)
    }

    private var answer: String {
        (prompt.choices.filter(picked.contains) + [reply.trimmingCharacters(in: .whitespacesAndNewlines)])
            .filter { !$0.isEmpty }.joined(separator: ", ")
    }

    private func submit() {
        if !answer.isEmpty { conversation.answer(prompt, with: answer) }
    }
}

/// As tall as its content, up to a limit. A frame's `maxHeight` would take the whole limit for one line.
private struct CappedHeight: Layout {
    let limit: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let ideal = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: ideal.width, height: min(ideal.height, limit))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size))
    }
}

/// In place of the composer, in chats that belong to another platform.
struct ReadOnlyBar: View {
    @Environment(AppModel.self) private var model
    let conversation: ConversationState

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "lock.fill").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("You can read this chat here, but not reply").font(.callout.weight(.semibold))
                Text("It started on \(Self.platform(conversation.session?.source)). Hermes only lets API keys send to chats made with one, so reply there or start a new chat.")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(4)
            }
            Spacer(minLength: 0)
            Button("New Chat with \(conversation.agent.displayName)") { model.startNewChat(carrying: conversation) }
                .buttonStyle(.glassProminent)
        }
        .padding(14)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .padding(.horizontal, 20)
        .padding(.bottom, 14)
        .padding(.top, 6)
        .frame(maxWidth: 820)
        .frame(maxWidth: .infinity)
    }

    static func platform(_ source: String?) -> String {
        switch source?.lowercased() {
        case nil, "": "another app"
        case "cli": "the command line"
        case "tui": "the Hermes terminal app"
        case "gui", "desktop", "local": "Hermes Desktop"
        case "webui": "the Hermes web app"
        case "sms": "SMS"
        case "imessage": "iMessage"
        case "whatsapp": "WhatsApp"
        case let s?: ConversationState.toolLabel(s)
        }
    }
}

/// Which model answers in this chat, and how hard it thinks.
struct ModelMenu: View {
    @Environment(AppModel.self) private var model
    let conversation: ConversationState

    private var options: ModelOptions? { conversation.agent.modelOptions }

    private var current: ModelChoice? {
        conversation.model ?? options?.model.map { ModelChoice(provider: options?.provider, model: $0) }
    }

    var body: some View {
        Menu {
            if let options {
                ForEach(options.providers.filter { !$0.models.isEmpty }) { modelMenu($0) }
                if let current { effortPicker(current) }
            } else {
                Text("Loading models…")
            }
        } label: {
            Image(systemName: conversation.model == nil ? "cpu" : "cpu.fill")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(conversation.model == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(conversation.agent.tint))
                .frame(width: 24, height: 26)
                .contentShape(.rect)
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(hint)
        .accessibilityLabel("Model")
        .accessibilityValue(current?.model ?? "Default")
        .task { await model.loadModelOptions(conversation.agent) }
    }

    private var hint: String {
        guard let current else { return "Choose a model for this chat" }
        let effort = current.effort.map { ", reasoning: \($0)" } ?? ""
        return "Model: \(current.model)\(effort)\nApplies to this chat, from the next message."
    }

    private func modelMenu(_ provider: ModelOptions.Provider) -> some View {
        Menu(provider.name) {
            ForEach(provider.models, id: \.self) { name in
                Toggle(name, isOn: Binding(
                    get: { current?.model == name && (current?.provider ?? provider.slug) == provider.slug },
                    set: { _ in conversation.setModel(ModelChoice(provider: provider.slug, model: name, effort: conversation.model?.effort)) }))
            }
        }
    }

    @ViewBuilder private func effortPicker(_ current: ModelChoice) -> some View {
        Divider()
        Picker("Reasoning", selection: Binding(
            get: { conversation.model?.effort },
            set: { conversation.setModel(ModelChoice(provider: current.provider, model: current.model, effort: $0)) }
        )) {
            Text("Default").tag(String?.none)
            ForEach(ModelChoice.efforts, id: \.self) { effort in
                Text(effort == "none" ? "Off" : effort.capitalized).tag(String?.some(effort))
            }
        }
    }
}
