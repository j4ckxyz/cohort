import AppKit
import CryptoKit
import HermesKit
import Observation

/// Images shown in chats, plus the files your agents attach to replies.
///
/// - Web images are fetched once and cached on disk.
/// - `data:` images are decoded in place.
/// - Agent attachments (`MEDIA:/path` on the Hermes host) come from the gateway when they're needed.
///   The API server has no file endpoint: it inlines image attachments only in a *live* reply, so
///   Cohort keeps those bytes, keyed by host and path, and shows them whenever that path appears again.
@MainActor
@Observable
public final class MediaStore {
    public enum Phase { case loading, loaded(NSImage), failed }

    private(set) var phases: [String: Phase] = [:]
    private(set) var captured: [String: URL] = [:]
    private(set) var youTubeTitles: [String: (title: String, author: String?)] = [:]

    @ObservationIgnored private var requestedTitles: Set<String> = []
    @ObservationIgnored private var requestedFiles: Set<String> = []
    @ObservationIgnored private let imageDir: URL?
    @ObservationIgnored private let capturedDir: URL?
    @ObservationIgnored private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 20
        config.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh) Cohort"]
        return URLSession(configuration: config)
    }()
    static let maxBytes = 25 * 1024 * 1024

    public init(capturedDirectory: URL?) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: "Images")
        imageDir = caches
        // No app data folder (previews, snapshots): keep captures for this run only.
        capturedDir = (capturedDirectory ?? FileManager.default.temporaryDirectory.appending(path: "Cohort-\(UUID().uuidString)"))
            .appending(path: "Media")
        for dir in [imageDir, capturedDir].compactMap({ $0 }) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        loadCapturedIndex()
    }

    // MARK: Images

    /// Current state for an image URL; starts loading it the first time (safe to call from `body`).
    func phase(for url: URL) -> Phase {
        let key = Self.key(url.absoluteString)
        if let p = phases[key] { return p }
        phases[key] = .loading
        Task { await load(url, key: key) }
        return .loading
    }

    private func load(_ url: URL, key: String) async {
        let image: NSImage?
        switch url.scheme {
        case "data":
            image = MessageContent.decodeDataURL(url.absoluteString).0.flatMap(NSImage.init(data:))
        case "file":
            image = NSImage(contentsOf: url)
        default:
            let file = imageDir?.appending(path: key)
            if let file, let cached = NSImage(contentsOf: file) {
                image = cached
            } else if let (data, response) = try? await session.data(from: url),
                      (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                      data.count <= Self.maxBytes, let fetched = NSImage(data: data) {
                if let file { try? data.write(to: file) }
                image = fetched
            } else {
                image = nil
            }
        }
        // Tracking pixels, spacers and broken images just disappear.
        guard let image, image.isValid, image.size.width >= 24, image.size.height >= 24 else {
            phases[key] = .failed
            return
        }
        phases[key] = .loaded(image)
    }

    // MARK: Agent attachments captured from live replies

    public func capturedFile(path: String, host: String) -> URL? { captured[Self.key(host + "\u{0}" + path)] }

    func capture(_ data: Data, mime: String?, path: String, host: String) {
        guard let dir = capturedDir, data.count <= Self.maxBytes else { return }
        let key = Self.key(host + "\u{0}" + path)
        let ext = (path as NSString).pathExtension.isEmpty ? Self.ext(for: mime) : (path as NSString).pathExtension
        let file = dir.appending(path: key + "." + ext)
        do {
            try data.write(to: file, options: .atomic)
            captured[key] = file
            saveCapturedIndex()
        } catch {}
    }

    /// Get a picture from the server it's on, once per launch.
    func fetch(path: String, host: String, from client: any HermesTransport) async {
        let key = Self.key(host + "\u{0}" + path)
        guard captured[key] == nil, !requestedFiles.contains(key) else { return }
        requestedFiles.insert(key)
        guard let url = await client.picture(atPath: path) else { return }
        let (data, mime) = MessageContent.decodeDataURL(url)
        if let data { capture(data, mime: mime, path: path, host: host) }
    }

    private var indexURL: URL? { capturedDir?.appending(path: "index.json") }

    private func loadCapturedIndex() {
        guard let indexURL, let data = try? Data(contentsOf: indexURL),
              let index = try? JSONDecoder().decode([String: String].self, from: data), let dir = capturedDir else { return }
        for (key, name) in index {
            let file = dir.appending(path: name)
            if FileManager.default.fileExists(atPath: file.path) { captured[key] = file }
        }
    }

    private func saveCapturedIndex() {
        guard let indexURL else { return }
        let index = captured.mapValues(\.lastPathComponent)
        if let data = try? JSONEncoder().encode(index) { try? data.write(to: indexURL, options: .atomic) }
    }

    // MARK: YouTube

    /// Title and channel from YouTube's public oEmbed endpoint (no key, no cookies).
    func youTubeTitle(_ id: String) -> (title: String, author: String?)? {
        if let t = youTubeTitles[id] { return t }
        guard !requestedTitles.contains(id) else { return nil }
        requestedTitles.insert(id)
        Task {
            var c = URLComponents(string: "https://www.youtube.com/oembed")!
            c.queryItems = [.init(name: "url", value: "https://www.youtube.com/watch?v=\(id)"), .init(name: "format", value: "json")]
            guard let url = c.url, let (data, _) = try? await session.data(from: url),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let title = obj["title"] as? String else { return }
            youTubeTitles[id] = (title, obj["author_name"] as? String)
        }
        return nil
    }

    // MARK: Helpers

    static func key(_ s: String) -> String {
        SHA256.hash(data: Data(s.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func ext(for mime: String?) -> String {
        switch mime {
        case "image/jpeg": "jpg"
        case "image/gif": "gif"
        case "image/webp": "webp"
        case "image/bmp": "bmp"
        default: "png"
        }
    }
}
