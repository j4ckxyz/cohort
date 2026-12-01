import HermesKit
import QuickLook
import SwiftUI

/// What the menu bar acts on: one window's chat, and what that window is being asked to show.
@Observable
final class WindowState {
    struct ChatRef: Identifiable {
        let agent: AgentState
        let session: HermesSession
        var id: String { "\(agent.id)/\(session.id)" }
    }

    /// Only the main window has the sidebar.
    let isMain: Bool
    /// The chat this window shows.
    weak var chat: ConversationState?
    var renaming: ChatRef?
    var deleting: ChatRef?
    var attaching = false
    /// A picture or file shown with Quick Look.
    var quickLook: URL?
    /// Goes up each time Find is chosen.
    var finds = 0

    init(isMain: Bool) { self.isMain = isMain }

    /// The chat, once it's on the server: only then is there something to rename, pin or delete.
    var saved: ChatRef? {
        guard let chat, let session = chat.session else { return nil }
        return ChatRef(agent: chat.agent, session: session)
    }
}

extension SidebarItem {
    init(_ chat: WindowState.ChatRef) { self = .session(agent: chat.agent.id, id: chat.session.id) }
}

extension View {
    /// The questions a chat's commands ask, in whichever window they were chosen.
    func chatDialogs(_ window: WindowState) -> some View { modifier(ChatDialogs(window: window)) }
}

private struct ChatDialogs: ViewModifier {
    @Environment(AppModel.self) private var model
    @Bindable var window: WindowState

    func body(content: Content) -> some View {
        content
            .environment(window)
            .focusedSceneValue(window)
            .quickLookPreview($window.quickLook)
            .sheet(item: $window.renaming) { RenameChatSheet(agent: $0.agent, session: $0.session) }
            .confirmationDialog(
                "Delete “\(window.deleting.map { model.shown(SessionRow.title(of: $0.session)) } ?? "")”?",
                isPresented: Binding(get: { window.deleting != nil }, set: { if !$0 { window.deleting = nil } }),
                presenting: window.deleting
            ) { chat in
                Button("Delete Chat", role: .destructive) { Task { await model.deleteSession(chat.agent, chat.session) } }
                Button("Archive Instead") { Task { await model.archiveSession(chat.agent, chat.session) } }
            } message: { chat in
                Text("This deletes the chat and its messages from \(chat.agent.displayName)’s server, for every app that uses it. You can’t undo this. Archiving only hides it.")
            }
    }
}

/// One chat in a window of its own.
public struct ChatWindow: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var window = WindowState(isMain: false)
    let item: SidebarItem?

    public init(item: SidebarItem?) { self.item = item }

    public var body: some View {
        DetailView(item: item)
            .frame(minWidth: 420, minHeight: 360)
            .cohortWindow(model.appearance)
            .redacted(reason: model.appearance.hidePersonalInfo ? .privacy : [])
            .chatDialogs(window)
            // Deleted, archived, or its server logged out of.
            .onChange(of: isGone, initial: true) { if isGone { dismiss() } }
    }

    private var isGone: Bool {
        guard case .session(let agentID, let id)? = item else { return true }
        guard let agent = model.agent(agentID) else { return true }
        return model.wasRemoved(agent, sessionID: id)
    }
}

/// The Chat menu, and everything the other menus gain from knowing which window is in front.
struct ChatCommands: Commands {
    let model: AppModel
    @FocusedValue(WindowState.self) private var window
    @Environment(\.openWindow) private var openWindow

    private var chat: ConversationState? { window?.chat }

    var body: some Commands {
        CommandMenu("Chat") {
            Button("Stop") { chat?.stop() }
                .keyboardShortcut(".")
                .disabled(chat?.isBusy != true)
            Button("Attach Files…") { window?.attaching = true }
                .keyboardShortcut("a", modifiers: [.command, .shift])
                .disabled(chat == nil || chat?.agent.server == nil || chat?.isReadOnly == true)
            Divider()
            Button("Open in New Window") { if let c = window?.saved { openWindow(id: "chat", value: SidebarItem(c)) } }
                .keyboardShortcut("o", modifiers: [.command, .option])
                .disabled(window?.saved == nil || window?.isMain == false)
            Button("Rename…") { window?.renaming = window?.saved }
                .disabled(window?.saved == nil)
            Button(window?.saved?.session.pinned == true ? "Unpin" : "Pin") {
                if let c = window?.saved { Task { await model.togglePin(c.agent, c.session) } }
            }
            .disabled(window?.saved == nil)
            Divider()
            Button("Next Chat") { model.selectNextChat(1) }
                .keyboardShortcut(.tab, modifiers: .control)
                .disabled(window?.isMain != true)
            Button("Previous Chat") { model.selectNextChat(-1) }
                .keyboardShortcut(.tab, modifiers: [.control, .shift])
                .disabled(window?.isMain != true)
            Divider()
            Button("Archive") { if let c = window?.saved { Task { await model.archiveSession(c.agent, c.session) } } }
                .disabled(window?.saved == nil)
            Button("Delete…") { window?.deleting = window?.saved }
                .disabled(window?.saved == nil)
        }
        CommandGroup(before: .textEditing) {
            Button("Find Chats…") { window?.finds += 1 }
                .keyboardShortcut("f")
                .disabled(window?.isMain != true)
        }
        CommandGroup(after: .toolbar) {
            let look = model.appearance
            Button("Make Text Bigger") { look.textSize += 1 }
                .keyboardShortcut("+")
                .disabled(look.textSize >= AppearanceSettings.textSizes.upperBound)
            Button("Make Text Normal Size") { look.textSize = AppearanceSettings.normalTextSize }
                .disabled(look.textSize == AppearanceSettings.normalTextSize)
            Button("Make Text Smaller") { look.textSize -= 1 }
                .keyboardShortcut("-")
                .disabled(look.textSize <= AppearanceSettings.textSizes.lowerBound)
            Divider()
        }
    }
}
