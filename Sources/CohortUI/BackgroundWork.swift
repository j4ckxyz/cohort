import Foundation

/// A turn running on the server (`/v1/runs`). Saved so Cohort can follow it again after a relaunch.
public struct PendingRun: Codable, Equatable, Sendable {
    public var agentID: UUID
    public var sessionID: String
    public var runID: String
    /// Shown as the outgoing message until the server's transcript includes it.
    public var userText: String
    public var startedAt: Date
}

/// A bot (Hermes profile) that one of your agents is creating.
public struct PendingBot: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(baseURL.absoluteString)|\(profile)" }
    public var displayName: String
    public var profile: String
    public var baseURL: URL
    /// The agent doing the work, and the chat it's doing it in.
    public var hostID: UUID
    public var sessionID: String
    public var startedAt: Date
    /// Set when setup didn't work; the row stays so you can see why.
    public var failure: String?
}
