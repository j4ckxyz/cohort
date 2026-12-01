import AppKit
import HermesKit
import SwiftUI
import UniformTypeIdentifiers

/// Attachments waiting in the composer, in a row above the text field.
struct AttachmentStrip: View {
    let conversation: ConversationState

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(conversation.draftAttachments) { attachment in
                    AttachmentChip(attachment: attachment) { conversation.removeAttachment(attachment.id) }
                        .transition(.scale(0.85).combined(with: .opacity))
                }
                if conversation.attachmentsLoading > 0 {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(.fill.secondary)
                        .frame(width: 56, height: 56)
                        .overlay { ProgressView().controlSize(.small) }
                        .accessibilityLabel("Preparing attachment")
                }
            }
            // Room for the remove buttons that sit on each chip's corner.
            .padding(.top, 7)
            .padding(.trailing, 7)
        }
        .scrollIndicators(.never)
        // A horizontal scroll view takes all the height it's offered; in the composer that would
        // push the whole transcript away.
        .frame(height: 63)
    }
}

private struct AttachmentChip: View {
    let attachment: ComposerAttachment
    let remove: () -> Void
    @State private var hovering = false

    var body: some View {
        content
            .overlay(alignment: .topTrailing) {
                Button(action: remove) {
                    Image(systemName: "xmark")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(Color.black.opacity(0.65), in: .circle)
                        .overlay { Circle().strokeBorder(.white.opacity(0.85), lineWidth: 1) }
                }
                .buttonStyle(.plain)
                .offset(x: 6, y: -6)
                .opacity(hovering ? 1 : 0.85)
                .help("Remove \(attachment.name)")
                .accessibilityLabel("Remove \(attachment.name)")
            }
            .onHover { hovering = $0 }
            .help("\(attachment.name)\n\(attachment.detail)")
            .contextMenu {
                if case .image(_, let file, _) = attachment.payload {
                    Button("Open") { NSWorkspace.shared.open(file) }
                }
                if let file = attachment.upload?.url {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                }
                Button("Remove", role: .destructive, action: remove)
            }
    }

    private var isArchive: Bool {
        UTType(filenameExtension: (attachment.name as NSString).pathExtension)?.conforms(to: .archive) == true
    }

    private var symbol: String {
        switch attachment.kind {
        case .image: "photo.fill"
        case .video: "film.fill"
        case .audio: "waveform"
        case .file: "chevron.left.forwardslash.chevron.right"
        default: isArchive ? "doc.zipper" : "doc.text.fill"
        }
    }

    private var tint: Color {
        switch attachment.kind {
        case .video: .purple
        case .audio: .pink
        case .file: .indigo
        default: isArchive ? .brown : .blue
        }
    }

    @ViewBuilder private var content: some View {
        switch attachment.payload {
        case .image(_, let file, let thumbnail):
            Group {
                if let image = NSImage(data: thumbnail) {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "photo").foregroundStyle(.secondary)
                }
            }
            .frame(width: 56, height: 56)
            .clipShape(.rect(cornerRadius: 12, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(.separator, lineWidth: 0.5) }
            .onTapGesture(count: 2) { NSWorkspace.shared.open(file) }
            .accessibilityElement()
            .accessibilityLabel("Picture: \(attachment.name)")
        case .document, .file:
            HStack(spacing: 8) {
                GlassSymbol(systemName: symbol, tint: tint, size: 32, squircle: true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(attachment.name)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(attachment.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.leading, 8)
            .padding(.trailing, 12)
            .frame(height: 56)
            .frame(maxWidth: 230, alignment: .leading)
            .background(.fill.secondary, in: .rect(cornerRadius: 12, style: .continuous))
            .accessibilityElement(children: .combine)
        }
    }
}

/// Shown over the chat while files are dragged onto it.
struct DropHighlight: View {
    let tint: Color
    var anyFile = false

    var body: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(tint, style: StrokeStyle(lineWidth: 2.5, dash: [9, 6]))
            .background(tint.opacity(0.08), in: .rect(cornerRadius: 18, style: .continuous))
            .overlay {
                VStack(spacing: 8) {
                    Image(systemName: "paperclip").font(.system(size: 30, weight: .medium))
                    Text("Drop to Attach").font(.title3.weight(.semibold))
                    Text(anyFile ? "Any file, up to \(AttachmentLoader.byteString(OutgoingMessage.maxFileBytes))" : "Pictures, PDFs, documents and text files")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .foregroundStyle(tint)
                .padding(24)
                .glassEffect(.regular, in: .rect(cornerRadius: 20))
            }
            .padding(10)
            .allowsHitTesting(false)
            .transition(.opacity)
    }
}

/// ⌘V with files or a picture on the clipboard attaches them instead of pasting text.
///
/// The composer's text field handles Paste itself and only understands text, so this watches for
/// the key equivalent in its window first and steps in only when the clipboard holds attachments.
struct PasteInterceptor: NSViewRepresentable {
    /// Return true when the paste was taken.
    var handle: (NSWindow) -> Bool

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.handle = handle
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) { view.handle = handle }

    final class MonitorView: NSView {
        var handle: ((NSWindow) -> Bool)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                      event.charactersIgnoringModifiers?.lowercased() == "v" else { return event }
                let eventWindow = event.window
                let taken = MainActor.assumeIsolated {
                    guard let self, let window = self.window, eventWindow === window else { return false }
                    return self.handle?(window) == true
                }
                return taken ? nil : event
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
