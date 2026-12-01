import Foundation

typealias JSON = [String: Any]

struct Failure: Error, CustomStringConvertible {
    let description: String
    init(_ d: String) { description = d }
}

/// Signs in with a username and password, then keeps only the session cookies.
final class SignIn {
    let base: URL
    private var cookies: [String: String] = [:]
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.httpShouldSetCookies = false        // handled here, so nothing is written to the shared cookie store
        c.httpCookieAcceptPolicy = .never
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c, delegate: NoRedirects(), delegateQueue: nil)
    }()

    init(base: URL) { self.base = base }

    var cookieNames: [String] { cookies.keys.sorted() }

    /// A request to the gateway's own origin only. Redirects are refused, so credentials can't follow one elsewhere.
    @discardableResult
    func request(_ method: String, _ path: String, body: JSON? = nil) async throws -> (Int, Any?) {
        var r = URLRequest(url: URL(string: path, relativeTo: base)!.absoluteURL)
        guard r.url?.host() == base.host() else { throw Failure("refusing to leave \(base.host() ?? "?")") }
        r.httpMethod = method
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if !cookies.isEmpty { r.setValue(cookies.map { "\($0)=\($1)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie") }
        let (data, response) = try await session.data(for: r)
        let http = response as! HTTPURLResponse
        if let headers = http.allHeaderFields as? [String: String], let url = r.url {
            for c in HTTPCookie.cookies(withResponseHeaderFields: headers, for: url) {
                if c.value.isEmpty { cookies[c.name] = nil } else { cookies[c.name] = c.value }
            }
        }
        return (http.statusCode, try? JSONSerialization.jsonObject(with: data))
    }

    func signIn(username: String, password: String) async throws {
        let (code, _) = try await request("POST", "/auth/password-login",
                                          body: ["provider": "basic", "username": username, "password": password])
        guard code == 200 else { throw Failure("password-login answered \(code)") }
    }

    func ticket() async throws -> String {
        let (code, json) = try await request("POST", "/api/auth/ws-ticket")
        guard code == 200, let t = (json as? JSON)?["ticket"] as? String else { throw Failure("ws-ticket answered \(code)") }
        return t
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }
}

/// One `/api/ws` connection speaking `hermes-gateway-v1`.
actor Socket {
    private let task: URLSessionWebSocketTask
    private var nextID = 0
    private var waiting: [Int: CheckedContinuation<Any, Error>] = [:]
    private(set) var events: [JSON] = []
    private(set) var requests: [JSON] = []
    private(set) var closed: String?
    private let origin: URL

    init(base: URL, ticket: String, sendOrigin: Bool = false) {
        origin = base
        var c = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        c.scheme = base.scheme == "https" ? "wss" : "ws"
        c.path = "/api/ws"
        var r = URLRequest(url: c.url!)
        r.setValue("hermes-gateway-v1, hermes-gateway-ticket.\(ticket)", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        if sendOrigin { r.setValue(base.absoluteString, forHTTPHeaderField: "Origin") }
        task = URLSession(configuration: .ephemeral).webSocketTask(with: r)
        task.maximumMessageSize = 32 << 20
        task.resume()
    }

    var subprotocol: String? { (task.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Sec-WebSocket-Protocol") }

    func listen() {
        Task {
            while true {
                do {
                    let m = try await task.receive()
                    guard case .string(let s) = m, let f = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? JSON else { continue }
                    handle(f)
                } catch {
                    let http = (task.response as? HTTPURLResponse)?.statusCode
                    closed = "code \(task.closeCode.rawValue), http \(http.map(String.init) ?? "-")"
                    for c in waiting.values { c.resume(throwing: Failure("socket closed: \(closed!)")) }
                    waiting = [:]
                    return
                }
            }
        }
    }

    private func handle(_ f: JSON) {
        if f["method"] != nil, f["id"] is String { requests.append(f); return }
        if let m = f["method"] as? String, m == "event", let p = f["params"] as? JSON { events.append(p); return }
        if let id = f["id"] as? Int, let c = waiting.removeValue(forKey: id) {
            if let e = f["error"] as? JSON {
                c.resume(throwing: Failure("\(e["code"] ?? "?") \(e["message"] ?? "?") \(e["data"].map { "\($0)" } ?? "")"))
            } else { c.resume(returning: f["result"] ?? NSNull()) }
        }
    }

    @discardableResult
    func call(_ method: String, _ params: JSON = [:], timeout: Double = 30) async throws -> JSON {
        nextID += 1
        let id = nextID
        let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": id, "method": method, "params": params])
        Task { try? await Task.sleep(for: .seconds(timeout)); expire(id, method) }
        let result = try await withCheckedThrowingContinuation { (c: CheckedContinuation<Any, Error>) in
            waiting[id] = c
            Task {
                do { try await task.send(.string(String(decoding: data, as: UTF8.self))) } catch { fail(id, error) }
            }
        }
        return result as? JSON ?? ["value": result]
    }

    func answer(_ request: JSON, _ result: JSON) async throws {
        let data = try JSONSerialization.data(withJSONObject: ["jsonrpc": "2.0", "id": request["id"]!, "result": result])
        try await task.send(.string(String(decoding: data, as: UTF8.self)))
    }

    private func expire(_ id: Int, _ m: String) { waiting.removeValue(forKey: id)?.resume(throwing: Failure("\(m) timed out")) }
    private func fail(_ id: Int, _ e: Error) { waiting.removeValue(forKey: id)?.resume(throwing: e) }

    func wait(_ seconds: Double, for test: @Sendable ([JSON], [JSON]) -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if test(events, requests) { return true }
            if closed != nil { return false }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return test(events, requests)
    }

    func clear() { events = []; requests = [] }
    func close() { task.cancel(with: .normalClosure, reason: nil) }
}
