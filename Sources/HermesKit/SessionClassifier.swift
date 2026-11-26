import Foundation

/// Decides which sessions are real conversations with a person and which are machine-made
/// (scheduled cron runs, delegated sub-agents, never-used empty shells).
///
/// Hermes stores *every* agent run as a session. Cron jobs in particular create one session
/// per firing, and older builds left them untitled with no preview — they show up as rows of
/// "Empty" chats in naive clients. Signals, strongest first:
///  - `source == "cron"` (set by the scheduler's session policy)
///  - id `cron_<job_id>_<YYYYmmdd_HHMMSS>` (scheduler-minted id, present on every version)
///  - `end_reason` mentioning cron (e.g. `cron_suppressed` for `[SILENT]` runs)
///  (a `[Cron delivery: …]` message on a chat platform is *not* hidden: it is the routine talking to you)
///  - `source` of `subagent`/`delegate`, or `is_internal_child` (0.23+). A bare `parent_session_id`
///    is NOT used: user forks (/branch) set it too, and those are real conversations.
///  - no messages, no preview and no title (created but never used)
public enum SessionKind: String, Sendable, Hashable, CaseIterable {
    case conversation
    case cron
    case subagent
    case empty
}

public enum SessionClassifier {
    public static let automatedSources: Set<String> = ["cron", "scheduler", "subagent", "delegate", "delegation", "batch", "kanban"]

    public static func kind(of s: HermesSession) -> SessionKind {
        let source = (s.source ?? "").lowercased()
        let endReason = (s.end_reason ?? "").lowercased()

        if source == "cron" || source == "scheduler" || s.id.hasPrefix("cron_") || endReason.contains("cron") {
            return .cron
        }
        // A lone "[Cron delivery: …]" on a chat platform is a message the agent sent *you*, so it
        // stays a conversation (shown with a routine badge) — only the scheduler's own runs are hidden.
        if automatedSources.contains(source) || s.is_internal_child == true {
            return .subagent
        }
        let hasTitle = !(s.title ?? "").trimmingCharacters(in: .whitespaces).isEmpty
        let hasPreview = !(s.preview ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if (s.message_count ?? 0) == 0 && !hasPreview && !hasTitle {
            return .empty
        }
        return .conversation
    }

    public static func isUserFacing(_ s: HermesSession) -> Bool {
        kind(of: s) == .conversation && s.hidden != true && s.archived != true
    }

    /// For a cron session id `cron_<job>_<YYYYmmdd>_<HHMMSS>`, the job id.
    public static func cronJobID(of s: HermesSession) -> String? {
        guard s.id.hasPrefix("cron_") else { return nil }
        var parts = s.id.dropFirst(5).split(separator: "_")
        guard parts.count >= 3 else { return nil }
        parts.removeLast(2)
        return parts.joined(separator: "_")
    }
}
