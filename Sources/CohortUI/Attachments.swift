import AppKit
import HermesKit
import ImageIO
import PDFKit
import UniformTypeIdentifiers

/// A file or picture waiting in the composer.
///
/// Pictures are scaled down and re-encoded, for the model to look at. A gateway takes any other file as
/// it is. The API server takes only pictures and text, so there documents are turned into text Cohort can
/// inline: plain text and code as-is, PDFs and Word/RTF documents by extracting their text.
public nonisolated struct ComposerAttachment: Identifiable, Equatable, Sendable {
    public enum Payload: Equatable, Sendable {
        /// `file` is the encoded image on disk, shown in the chat while the reply comes in.
        case image(dataURL: String, file: URL, thumbnail: Data)
        case document(text: String, note: String?)
        /// A copy of the file, uploaded when the message is sent.
        case file(URL, text: Int?)
    }

    public let id = UUID()
    public var name: String
    public var payload: Payload
    /// One line under the name: "PNG · 1.2 MB", "PDF · 3 pages".
    public var detail: String

    public var isImage: Bool { if case .image = payload { true } else { false } }

    /// What this adds to the request body.
    var requestBytes: Int {
        switch payload {
        case .image(let url, _, _): url.utf8.count
        case .document(let text, _): text.utf8.count
        case .file: 0
        }
    }

    var textLength: Int {
        if case .document(let text, let note) = payload {
            return OutgoingMessage.attachedFileBlock(name: name, body: text, note: note).unicodeScalars.count + 2
        }
        return 0
    }

    /// The file itself goes to the server.
    var upload: (url: URL, text: Int?)? { if case .file(let url, let text) = payload { (url, text) } else { nil } }

    /// Delete the copy of the file.
    func discard() {
        if let file = upload?.url { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
    }

    var kind: MediaKind {
        if upload != nil, [.image, .video, .audio].contains(MediaKind.from(path: name)) { return MediaKind.from(path: name) }
        return isImage ? .image : (UTType(filenameExtension: (name as NSString).pathExtension)?.conforms(to: .sourceCode) == true ? .file : .document)
    }
}

public nonisolated struct AttachmentFailure: Error, Equatable, Sendable {
    public var name: String
    public var reason: String
    public var message: String { "Couldn’t attach “\(name)”: \(reason)" }
}

/// Turns files, pasted pictures and dropped items into composer attachments. Runs off the main actor.
nonisolated enum AttachmentLoader {
    static let maxImageEdge = 2048
    /// Images at or under this size and edge go up untouched (no re-encode).
    static let passthroughBytes = 2_000_000
    /// Pictures with transparency stay PNG up to this size, then become JPEG on white.
    static let maxPNGBytes = 1_500_000
    static let maxReadBytes = 25 * 1024 * 1024
    static let maxPDFBytes = 200 * 1024 * 1024

    static let scratch: URL = {
        let dir = FileManager.default.temporaryDirectory.appending(path: "Cohort-Attachments")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // What an earlier launch left behind.
        for old in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.addedToDirectoryDateKey])) ?? [] {
            if let added = (try? old.resourceValues(forKeys: [.addedToDirectoryDateKey]))?.addedToDirectoryDate, added < .now.addingTimeInterval(-86_400) {
                try? FileManager.default.removeItem(at: old)
            }
        }
        return dir
    }()

    static func keep(_ url: URL, name: String) -> URL? {
        let dir = scratch.appending(path: UUID().uuidString)
        let copy = dir.appending(path: name.replacingOccurrences(of: "/", with: "_"))
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: url, to: copy)
            return copy
        } catch { return nil }
    }

    // MARK: Files

    /// `asFile`: the server takes files as they are.
    static func load(url: URL, textBudget: Int, asFile: Bool = false) throws -> ComposerAttachment {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentTypeKey, .fileSizeKey, .isPackageKey])
        if asFile {
            let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .data
            if type.conforms(to: .image), !type.conforms(to: .svg), let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let picture = try? image(from: source, original: (values?.fileSize ?? 0) <= passthroughBytes ? try? Data(contentsOf: url) : nil, name: name) {
                return picture
            }
            return try file(url, name: name, isDirectory: values?.isDirectory == true, type: type)
        }
        if values?.isDirectory == true && values?.isPackage != true {
            throw AttachmentFailure(name: name, reason: "folders can’t be sent. Attach the files inside it instead.")
        }
        let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension) ?? .data
        let size = values?.fileSize ?? 0

        // SVG is an image to the system but text to a model.
        if type.conforms(to: .image), !type.conforms(to: .svg) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                throw AttachmentFailure(name: name, reason: "the image couldn’t be read.")
            }
            let original = size <= passthroughBytes ? try? Data(contentsOf: url) : nil
            return try image(from: source, original: original, name: name)
        }
        if type.conforms(to: .pdf) {
            guard size <= maxPDFBytes else { throw tooBig(name, size) }
            return try pdf(url: url, name: name, budget: textBudget)
        }
        if type.conforms(to: .rtf) || type.conforms(to: .rtfd) || type.conforms(to: .flatRTFD)
            || ["doc", "docx", "odt", "wordml"].contains(url.pathExtension.lowercased()) {
            guard size <= maxReadBytes else { throw tooBig(name, size) }
            guard let doc = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) else {
                throw AttachmentFailure(name: name, reason: "the document couldn’t be opened.")
            }
            return try document(doc.string, name: name, kindLabel: type.localizedDescription.map(capitalizedFirst) ?? "Document",
                                budget: textBudget)
        }
        if type.conforms(to: .audiovisualContent) || type.conforms(to: .audio) || type.conforms(to: .movie) {
            throw AttachmentFailure(name: name, reason: needsSignIn)
        }
        if type.conforms(to: .archive) || type.conforms(to: .executable) || type.conforms(to: .diskImage) {
            throw AttachmentFailure(name: name, reason: needsSignIn)
        }
        // Anything else that turns out to be text: code, logs, configs, CSV, JSON, files with no extension.
        guard size <= maxReadBytes else { throw tooBig(name, size) }
        guard let data = try? Data(contentsOf: url) else {
            throw AttachmentFailure(name: name, reason: "the file couldn’t be read.")
        }
        guard let text = decodeText(data) else {
            throw AttachmentFailure(name: name, reason: needsSignIn)
        }
        let label = type == .data ? "Text" : (type.localizedDescription.map(capitalizedFirst) ?? "Text")
        return try document(text, name: name, kindLabel: label, budget: textBudget)
    }

    static let needsSignIn = "an API key can only send pictures and text. Sign in to this server to send any file (File ▸ Add Server…)."

    // MARK: Any file

    /// A copy of `url`, so it's still there (and still readable) when the message is sent. Folders, and the
    /// folders that pass for files on a Mac, go as a zip archive.
    private static func file(_ url: URL, name: String, isDirectory: Bool, type: UTType) throws -> ComposerAttachment {
        let dir = scratch.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = isDirectory ? name + ".zip" : name
        let copy = dir.appending(path: name)
        do {
            if isDirectory {
                var problem: NSError?
                var failure: Error?
                // For uploading, the system hands over a zip archive of a folder.
                NSFileCoordinator().coordinate(readingItemAt: url, options: .forUploading, error: &problem) { zip in
                    do { try FileManager.default.copyItem(at: zip, to: copy) } catch { failure = error }
                }
                if let failure = failure ?? problem { throw failure }
            } else {
                // Also waits for a file that's still in iCloud. The size first: copying is free only on the same disk.
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                guard size <= OutgoingMessage.maxFileBytes else { throw tooBigToSend(name, size) }
                var problem: NSError?
                var failure: Error?
                NSFileCoordinator().coordinate(readingItemAt: url, error: &problem) { source in
                    do { try FileManager.default.copyItem(at: source, to: copy) } catch { failure = error }
                }
                if let failure = failure ?? problem { throw failure }
            }
            let size = (try? copy.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            guard size <= OutgoingMessage.maxFileBytes else { throw tooBigToSend(name, size) }
            let label = isDirectory ? "Zip archive" : type == .data || type.isDynamic ? url.pathExtension.isEmpty ? "File" : url.pathExtension.uppercased()
                : type.localizedDescription.map(capitalizedFirst) ?? "File"
            return ComposerAttachment(name: name, payload: .file(copy, text: textSize(copy, size: size, type: type)),
                                      detail: "\(label) · \(byteString(size))")
        } catch {
            try? FileManager.default.removeItem(at: dir)
            if error is AttachmentFailure { throw error }
            throw AttachmentFailure(name: name, reason: (error as NSError).code == NSFileReadNoPermissionError
                ? "Cohort isn’t allowed to read it." : "it couldn’t be read.")
        }
    }

    /// How long a text file is, nil for anything else.
    private static func textSize(_ url: URL, size: Int, type: UTType) -> Int? {
        if [UTType.pdf, .archive, .audiovisualContent].contains(where: type.conforms(to:)) { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let start = (try? handle.read(upToCount: 8192)) ?? Data()
        return start.isEmpty || start.contains(0) ? nil : size
    }

    private static func tooBigToSend(_ name: String, _ size: Int) -> AttachmentFailure {
        AttachmentFailure(name: name, reason: "it’s \(byteString(size)), and the limit is \(byteString(OutgoingMessage.maxFileBytes)).")
    }

    // MARK: Images

    static func load(imageData data: Data, name: String) throws -> ComposerAttachment {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw AttachmentFailure(name: name, reason: "the picture couldn’t be read.")
        }
        return try image(from: source, original: data.count <= passthroughBytes ? data : nil, name: name)
    }

    private static func image(from source: CGImageSource, original: Data?, name: String) throws -> ComposerAttachment {
        guard CGImageSourceGetCount(source) > 0 else { throw AttachmentFailure(name: name, reason: "the picture is empty.") }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
        let sourceType = CGImageSourceGetType(source) as String?
        let webSafe: [String] = [UTType.png.identifier, UTType.jpeg.identifier, UTType.gif.identifier, UTType.webP.identifier]

        let data: Data
        let mime: String
        // Send small, already web-friendly pictures as they are (keeps GIFs animated).
        if let original, let sourceType, webSafe.contains(sourceType), orientation == 1,
           max(width, height) <= maxImageEdge, original.count <= passthroughBytes {
            data = original
            mime = UTType(sourceType)?.preferredMIMEType ?? "image/png"
        } else {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxImageEdge,
            ]
            guard let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                throw AttachmentFailure(name: name, reason: "the picture couldn’t be decoded.")
            }
            let alpha = ![CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(cg.alphaInfo)
            if alpha, let png = encode(cg, as: .png), png.count <= maxPNGBytes {
                (data, mime) = (png, "image/png")
            } else if let jpeg = encode(alpha ? flattened(cg) ?? cg : cg, as: .jpeg, quality: 0.85) {
                (data, mime) = (jpeg, "image/jpeg")
            } else {
                throw AttachmentFailure(name: name, reason: "the picture couldn’t be converted.")
            }
        }

        let ext = UTType(mimeType: mime)?.preferredFilenameExtension ?? "png"
        let file = scratch.appending(path: UUID().uuidString + "." + ext)
        try? data.write(to: file)
        let thumbOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 160,
        ]
        let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary).flatMap { encode($0, as: .png) } ?? Data()
        let format = (UTType(mimeType: mime)?.preferredFilenameExtension ?? "image").uppercased()
        let dataURL = "data:\(mime);base64," + data.base64EncodedString()
        return ComposerAttachment(name: name, payload: .image(dataURL: dataURL, file: file, thumbnail: thumb),
                                  detail: "\(format) · \(byteString(data.count))")
    }

    /// `image` drawn over white, so a JPEG of it doesn't turn transparent areas black.
    private static func flattened(_ image: CGImage) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        ctx.setFillColor(.white)
        ctx.fill(rect)
        ctx.draw(image, in: rect)
        return ctx.makeImage()
    }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double? = nil) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        var props: [CFString: Any] = [:]
        if let quality { props[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    // MARK: Documents

    private static func pdf(url: URL, name: String, budget: Int) throws -> ComposerAttachment {
        guard let doc = PDFDocument(url: url) else { throw AttachmentFailure(name: name, reason: "the PDF couldn’t be opened.") }
        if doc.isLocked { throw AttachmentFailure(name: name, reason: "the PDF is password protected.") }
        var text = ""
        var pagesRead = 0
        for i in 0..<doc.pageCount {
            guard let page = doc.page(at: i) else { continue }
            let pageText = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            text += (text.isEmpty ? "" : "\n\n") + "--- Page \(i + 1) ---\n" + pageText
            pagesRead = i + 1
            if text.count > budget { break }
        }
        let hasText = text.replacingOccurrences(of: #"--- Page \d+ ---"#, with: "", options: .regularExpression)
            .contains { !$0.isWhitespace }
        guard hasText else {
            throw AttachmentFailure(name: name, reason: "the PDF has no selectable text (it may be scanned). Try attaching screenshots of its pages.")
        }
        let pages = "\(doc.pageCount) page\(doc.pageCount == 1 ? "" : "s")"
        var attachment = try document(text, name: name, kindLabel: "PDF", budget: budget)
        attachment.detail = "PDF · " + pages + (pagesRead < doc.pageCount || attachment.detail.contains("cut") ? " · cut short" : "")
        return attachment
    }

    /// `text` inlined as a document, cut to fit `budget` characters of the turn's text.
    static func document(_ text: String, name: String, kindLabel: String, budget: Int) throws -> ComposerAttachment {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AttachmentFailure(name: name, reason: "it’s empty.") }
        let overhead = OutgoingMessage.attachedFileBlock(name: name, body: "", note: "cut short: showing the first 0000000 of 0000000 characters").unicodeScalars.count + 2
        let room = budget - overhead
        guard room >= 500 else {
            throw AttachmentFailure(name: name, reason: "the message already has as much text as Hermes accepts (64 KB). Send this one separately.")
        }
        // Hermes counts code points, and an emoji can be several.
        let length = trimmed.unicodeScalars.count
        if length <= room {
            return ComposerAttachment(name: name, payload: .document(text: trimmed, note: nil),
                                      detail: "\(kindLabel) · \(byteString(trimmed.utf8.count))")
        }
        let cut = String(String.UnicodeScalarView(trimmed.unicodeScalars.prefix(room)))
        let note = "cut short: showing the first \(room) of \(length) characters"
        return ComposerAttachment(name: name, payload: .document(text: cut, note: note),
                                  detail: "\(kindLabel) · cut short (\(Int(Double(room) / Double(length) * 100))%)")
    }

    /// UTF-8 (or UTF-16 with a BOM) text with no NUL bytes; `nil` for binary data.
    static func decodeText(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        if data.prefix(8192).contains(0) { return nil }
        return String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
    }

    private static func tooBig(_ name: String, _ size: Int) -> AttachmentFailure {
        AttachmentFailure(name: name, reason: "it’s too large (\(byteString(size))).")
    }

    /// "shell script" → "Shell script".
    static func capitalizedFirst(_ s: String) -> String { s.prefix(1).uppercased() + s.dropFirst() }

    static func byteString(_ n: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file)
    }
}

// MARK: - Pasteboard

/// What ⌘V should attach instead of pasting as text.
enum PastedAttachments {
    case files([URL])
    case image(Data, name: String)

    /// Files copied in Finder, or a picture on its own (a screenshot, "Copy Image" in a browser).
    /// Text copied from a document can carry a picture of itself too; that stays a text paste.
    static func read(_ pb: NSPasteboard) -> PastedAttachments? {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
            return .files(urls)
        }
        let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff, .init(UTType.jpeg.identifier), .init(UTType.heic.identifier),
                                                         .init(UTType.gif.identifier), .init(UTType.webP.identifier)]
        guard let type = pb.availableType(from: imageTypes), let data = pb.data(forType: type) else { return nil }
        if let string = pb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty {
            // A browser's "Copy Image" may add the image's address; anything longer is real text.
            let isLink = !string.contains(where: \.isWhitespace) && (string.hasPrefix("http://") || string.hasPrefix("https://"))
            if !isLink { return nil }
        }
        return .image(data, name: String(localized: "Pasted Image"))
    }
}
