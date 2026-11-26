import AppKit
import Observation
import SwiftUI

/// Website icons shown in front of links. Fetched straight from each site (its `/favicon.ico`, else
/// the `<link rel=icon>` on its home page) — like a browser would, no third-party icon service —
/// and cached on disk.
@Observable
public final class FaviconStore {
    private(set) var icons: [String: NSImage] = [:]
    @ObservationIgnored private var requested: Set<String> = []
    @ObservationIgnored private let cacheDir: URL? = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?.appending(path: "Favicons")
        if let dir { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        return dir
    }()
    @ObservationIgnored private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 6
        config.httpAdditionalHeaders = ["User-Agent": "Mozilla/5.0 (Macintosh) Cohort"]
        return URLSession(configuration: config)
    }()

    /// The icon if we have it; otherwise starts fetching it (safe to call from `body`).
    func icon(for url: URL) -> NSImage? {
        guard let host = url.host()?.lowercased(), url.scheme?.hasPrefix("http") == true else { return nil }
        if let icon = icons[host] { return icon }
        if !requested.contains(host) {
            requested.insert(host)
            Task { await load(host) }
        }
        return nil
    }

    private func load(_ host: String) async {
        let file = cacheDir?.appending(path: host + ".png")
        if let file, let image = NSImage(contentsOf: file) { icons[host] = image.roundedIcon(); return }
        guard let data = await fetchIcon(host), let image = NSImage(data: data), image.isValid else { return }
        let icon = image.roundedIcon()
        icons[host] = icon
        if let file, let tiff = icon.tiffRepresentation,
           let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            try? png.write(to: file)
        }
    }

    private func fetchIcon(_ host: String) async -> Data? {
        if let ico = URL(string: "https://\(host)/favicon.ico"), let data = await get(ico), NSImage(data: data) != nil { return data }
        guard let home = URL(string: "https://\(host)/"), let html = await get(home).flatMap({ String(data: $0.prefix(200_000), encoding: .utf8) }),
              let href = Self.iconHref(in: html), let icon = URL(string: href, relativeTo: home)?.absoluteURL else { return nil }
        return await get(icon)
    }

    private func get(_ url: URL) async -> Data? {
        guard let (data, response) = try? await session.data(from: url),
              let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty else { return nil }
        return data
    }

    static func iconHref(in html: String) -> String? {
        let pattern = #"<link\b[^>]*\brel=["']?[^"'>]*\bicon\b[^>]*>"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        for match in regex.matches(in: html, range: NSRange(html.startIndex..., in: html)) {
            guard let r = Range(match.range, in: html) else { continue }
            let tag = String(html[r])
            if let href = tag.firstMatch(of: /href=["']([^"']+)["']/)?.1 { return String(href) }
        }
        return nil
    }
}

private extension NSImage {
    /// 14 pt, softly rounded — sized to sit on a line of body text.
    func roundedIcon(side: CGFloat = 14) -> NSImage {
        let out = NSImage(size: NSSize(width: side, height: side))
        out.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .high
        let rect = NSRect(x: 0, y: 0, width: side, height: side)
        NSBezierPath(roundedRect: rect, xRadius: side * 0.22, yRadius: side * 0.22).addClip()
        draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        out.unlockFocus()
        return out
    }
}
