import Foundation

/// Every failure the app can show. Each case carries enough context to tell the user what
/// actually went wrong and what to do about it — never a bare "request failed".
public enum HermesError: Error, Sendable, Equatable {
    /// The URL could not be parsed or uses an unsupported scheme.
    case invalidURL(String)
    /// DNS, TLS, refused connection, timeout, offline… (`URLError` code + host).
    case unreachable(host: String, reason: String)
    /// The URL answered, but it is the Hermes web dashboard (it redirects to /login).
    case dashboardNotAPIServer
    /// The URL is the Hermes API server, which has no username and password sign-in.
    case apiServerNotGateway
    /// This bot is signed in to with a username and password, so a key changes nothing.
    case apiKeyForGateway
    /// The username or password is wrong.
    case signInRejected
    /// Too many sign-ins in a minute; the server refuses even the right password for a while.
    case signInLimited
    /// The gateway's session ended (it lasts 30 days without use, or someone signed it out).
    case signInExpired
    /// The URL answered with something that is not a Hermes API server at all.
    case notHermes(detail: String)
    /// 401 — key missing/wrong. `profileScoped` is true when hitting /p/<profile>/.
    case unauthorized(profileScoped: Bool)
    /// 403 — authenticated but not allowed.
    case forbidden(String)
    /// Route missing on this server version.
    case unsupported(feature: String, serverVersion: String?)
    /// The server is older than the minimum this app can talk to at all.
    case incompatibleVersion(serverVersion: String?, reason: String)
    /// Profile prefix not served (multiplexing disabled or profile unknown).
    case profileNotFound(String)
    /// 429 / concurrency cap.
    case rateLimited(retryAfter: Int?)
    /// Any other non-2xx with the server's own message.
    case server(status: Int, message: String, code: String?)
    /// Response body did not match what we expected.
    case decoding(String)
    /// The agent run ended in failure (SSE run.failed etc.).
    case runFailed(String)
    /// The reply was cut off: the connection dropped, or Hermes restarted mid-turn.
    case interrupted(String?)
    /// The server no longer knows this run, so there is nothing left to wait for.
    case runLost
    /// Hermes restarted mid-turn and can't tell whether it finished. The chat is held until
    /// someone acknowledges it.
    case runUnknown
    /// 409 `permission_denied`: this chat belongs to another platform (Discord, the CLI, …), and
    /// Hermes doesn't let API keys write to it.
    case readOnlyChat
    case cancelled
}

extension HermesError {
    /// Worth retrying as-is: the network dropped or the server was briefly busy.
    public var isTransient: Bool {
        switch self {
        case .unreachable, .rateLimited: true
        case .server(let status, _, _): status >= 500
        default: false
        }
    }
}

extension HermesError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .invalidURL(let s):
            "“\(s)” isn’t a valid server address."
        case .unreachable(let host, _):
            "Can’t reach \(host)."
        case .dashboardNotAPIServer:
            "This address takes a username and password, not an API key."
        case .apiServerNotGateway:
            "This address takes an API key, not a username and password."
        case .apiKeyForGateway:
            "This bot is already here."
        case .signInRejected:
            "The username or password was rejected."
        case .signInLimited:
            "Too many tries to sign in."
        case .signInExpired:
            "You’ve been signed out of this server."
        case .notHermes:
            "This server isn’t a Hermes server."
        case .unauthorized(let scoped):
            scoped ? "This profile rejected the API key." : "The API key was rejected."
        case .forbidden:
            "The server refused this request."
        case .unsupported(let feature, let version):
            "\(feature) isn’t supported by Hermes \(version ?? "on this server")."
        case .incompatibleVersion(let version, _):
            "Incompatible Hermes version\(version.map { " (\($0))" } ?? "")."
        case .profileNotFound(let p):
            "The profile “\(p)” isn’t available on this server."
        case .rateLimited:
            "The agent is busy."
        case .server(let status, let message, _):
            message.isEmpty ? "The server returned an error (\(status))." : message
        case .decoding:
            "The server sent a response this app doesn’t understand."
        case .runFailed(let msg):
            msg.isEmpty ? "The agent couldn’t finish this reply." : msg
        case .interrupted:
            "The reply was cut off."
        case .runLost:
            "The server has no record of this reply."
        case .runUnknown:
            "Hermes restarted before this reply finished."
        case .readOnlyChat:
            "Cohort can’t send messages to this chat."
        case .cancelled:
            "Cancelled."
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .invalidURL:
            "Enter the full address, for example https://my-server.tailnet.ts.net."
        case .unreachable(_, let reason):
            "\(reason) Check the address and port, that the Hermes gateway is running, and that this Mac is on the same network or tailnet."
        case .dashboardNotAPIServer:
            "It’s the Hermes gateway. Choose Username & Password above, or enter the API server’s address (port 8642 by default) to use a key."
        case .apiServerNotGateway:
            "It’s the Hermes API server. Enter the address you open Hermes at in a browser, or choose API Key above."
        case .apiKeyForGateway:
            "You’re signed in to it with a username and password."
        case .signInRejected:
            "Use the same username and password as for Hermes in a browser. After several wrong tries the server makes you wait a minute."
        case .signInLimited:
            "The server is refusing sign-ins for now. Wait a minute, then try again."
        case .signInExpired:
            "Sign in again to carry on."
        case .notHermes(let detail):
            "\(detail) Make sure the address is the one you open Hermes at in a browser."
        case .unauthorized(let scoped):
            scoped
                ? "In multi-profile mode every profile needs its own API_SERVER_KEY (from ~/.hermes/profiles/<name>/.env). The default profile’s key won’t work here."
                : "Copy API_SERVER_KEY from ~/.hermes/.env on the server and paste it here."
        case .forbidden(let msg):
            msg
        case .unsupported:
            "Update Hermes on the server (hermes update) to use this feature."
        case .incompatibleVersion(_, let reason):
            reason + " Update Hermes on the server with “hermes update”, then try again."
        case .profileNotFound:
            "It may have been renamed or removed on the server. Connecting with an API key also needs gateway.multiplex_profiles to be on."
        case .rateLimited(let after):
            after.map { "Try again in \($0) seconds." } ?? "Too many runs are in progress. Try again shortly."
        case .server(_, _, let code):
            code.map { "Error code: \($0)" }
        case .decoding(let detail):
            "The server may be running a newer or older Hermes than this app expects. (\(detail))"
        case .interrupted(let detail):
            [detail, "What arrived is kept above. You can send the message again."].compactMap { $0 }.joined(separator: " ")
        case .runLost:
            "Hermes may have restarted. If the reply doesn’t appear, send the message again."
        case .runUnknown:
            "It can’t tell whether the work was done, so it’s holding new messages in this chat. Check anything that matters, then continue."
        case .readOnlyChat:
            "It started on another platform, and Hermes only lets an API key write to chats started through its API. Reply there, or start a new chat here."
        case .runFailed:
            "Try sending the message again."
        case .cancelled:
            nil
        }
    }

    /// Single string for alerts and inline banners.
    public var fullMessage: String {
        [errorDescription, recoverySuggestion].compactMap { $0 }.joined(separator: " ")
    }

    static func from(_ urlError: URLError, host: String) -> HermesError {
        let reason: String = switch urlError.code {
        case .notConnectedToInternet: "This Mac is offline."
        case .cannotFindHost, .dnsLookupFailed: "The host name couldn’t be found."
        case .cannotConnectToHost: "Nothing is listening on that port."
        case .timedOut: "The connection timed out."
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot:
            "A secure (TLS) connection couldn’t be made."
        case .appTransportSecurityRequiresSecureConnection:
            "Plain http:// is only allowed for local or tailnet addresses."
        case .cancelled: "The request was cancelled."
        default: urlError.localizedDescription
        }
        if urlError.code == .cancelled { return .cancelled }
        return .unreachable(host: host, reason: reason)
    }
}
