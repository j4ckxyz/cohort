import AppKit
import Carbon.HIToolbox
import SwiftUI

/// A key with the modifiers held down with it.
public struct HotKey: Codable, Equatable, Sendable {
    public var keyCode: UInt16
    /// `NSEvent.ModifierFlags`, only ⌃ ⌥ ⇧ ⌘.
    public var modifiers: UInt

    static let kept: NSEvent.ModifierFlags = [.control, .option, .shift, .command]

    public init(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) {
        self.keyCode = keyCode
        self.modifiers = modifiers.intersection(Self.kept).rawValue
    }

    var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }

    private static let functionKeys: [Int: String] = [
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
        kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18",
        kVK_F19: "F19", kVK_F20: "F20"]
    private static let named: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "⎋", kVK_ANSI_KeypadEnter: "⌅",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞",
        kVK_PageDown: "⇟", kVK_Help: "Help"]

    /// A key that types nothing, so it can stand alone.
    var isFunctionKey: Bool { Self.functionKeys[Int(keyCode)] != nil }

    /// Would otherwise stop the key from typing, everywhere.
    var needsModifier: Bool { !isFunctionKey && flags.intersection([.command, .option, .control]).isEmpty }

    /// The way menus write modifiers: ⌃⌥⇧⌘.
    static func symbols(_ flags: NSEvent.ModifierFlags) -> [String] {
        [(NSEvent.ModifierFlags.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")].filter { flags.contains($0.0) }.map(\.1)
    }

    /// One string per key.
    public var keys: [String] { Self.symbols(flags) + [keyName] }
    public var display: String { keys.joined() }
    var spoken: String {
        ([(NSEvent.ModifierFlags.control, "Control"), (.option, "Option"), (.shift, "Shift"), (.command, "Command")]
            .filter { flags.contains($0.0) }.map(\.1) + [keyName]).joined(separator: " ")
    }

    var keyName: String {
        if let name = Self.named[Int(keyCode)] ?? Self.functionKeys[Int(keyCode)] { return name }
        return Self.character(keyCode)?.uppercased() ?? "Key \(keyCode)"
    }

    /// What the key types on the current keyboard.
    static func character(_ code: UInt16) -> String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var dead: UInt32 = 0, length = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let status = data.withUnsafeBytes {
            UCKeyTranslate($0.bindMemory(to: UCKeyboardLayout.self).baseAddress, code, UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()),
                           OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, chars.count, &length, &chars)
        }
        guard status == noErr, length > 0 else { return nil }
        let s = String(utf16CodeUnits: chars, count: length).trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
        return s.isEmpty ? nil : s
    }

    fileprivate var carbonModifiers: UInt32 {
        var m = 0
        if flags.contains(.command) { m |= cmdKey }
        if flags.contains(.option) { m |= optionKey }
        if flags.contains(.control) { m |= controlKey }
        if flags.contains(.shift) { m |= shiftKey }
        return UInt32(m)
    }

    /// Why this can't be the shortcut, if it can't.
    var problem: String? {
        if needsModifier { return String(localized: "Add ⌘, ⌥ or ⌃ to it.") }
        if let item = Self.menuItem(using: self) { return String(localized: "\(display) is already “\(item)” in Cohort.") }
        if Self.system.contains(self) { return String(localized: "macOS already uses \(display).") }
        return nil
    }

    private static func menuItem(using key: HotKey) -> String? {
        guard let typed = character(key.keyCode)?.lowercased() else { return nil }
        func find(_ menu: NSMenu) -> String? {
            for item in menu.items {
                if let found = item.submenu.flatMap(find) { return found }
                guard !item.keyEquivalent.isEmpty, item.keyEquivalent.lowercased() == typed else { continue }
                var flags = item.keyEquivalentModifierMask.intersection(HotKey.kept)
                if item.keyEquivalent != item.keyEquivalent.lowercased() { flags.insert(.shift) }
                if flags == key.flags { return item.title }
            }
            return nil
        }
        return NSApp?.mainMenu.flatMap(find)
    }

    /// Shortcuts macOS has for itself: Spotlight, screenshots, Mission Control…
    private static var system: [HotKey] {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr, let entries = list?.takeRetainedValue() as? [[String: Any]] else { return [] }
        return entries.compactMap { e in
            guard e[kHISymbolicHotKeyEnabled as String] as? Bool == true, let code = e[kHISymbolicHotKeyCode as String] as? Int,
                  let mods = e[kHISymbolicHotKeyModifiers as String] as? Int, (0..<0xFFFF).contains(code) else { return nil }
            var flags: NSEvent.ModifierFlags = []
            if mods & cmdKey != 0 { flags.insert(.command) }
            if mods & optionKey != 0 { flags.insert(.option) }
            if mods & controlKey != 0 { flags.insert(.control) }
            if mods & shiftKey != 0 { flags.insert(.shift) }
            return HotKey(keyCode: UInt16(code), modifiers: flags)
        }
    }
}

/// Listens for one shortcut whatever app is in front. Needs no permission: macOS tells Cohort about this
/// one combination and no other key.
final class GlobalHotKey {
    static let shared = GlobalHotKey()
    var pressed: () -> Void = {}
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private static let signature = OSType(0x434F_4854)   // COHT

    /// Listen for `key` instead. False if macOS wouldn't have it.
    @discardableResult
    func register(_ key: HotKey?) -> Bool {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        guard let key else { return true }
        if handler == nil {
            var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ in
                var id = EventHotKeyID()
                GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                  MemoryLayout<EventHotKeyID>.size, nil, &id)
                guard id.signature == OSType(0x434F_4854) else { return OSStatus(eventNotHandledErr) }
                MainActor.assumeIsolated { GlobalHotKey.shared.pressed() }
                return noErr
            }, 1, &spec, nil, &handler)
        }
        let status = RegisterEventHotKey(UInt32(key.keyCode), key.carbonModifiers, EventHotKeyID(signature: Self.signature, id: 1),
                                         GetEventDispatcherTarget(), 0, &ref)
        if status != noErr { ref = nil }
        return status == noErr
    }
}

/// Works out the shortcut from keys going down and up. It's the last one held, taken once every key is
/// let go, so you can change your mind while you're still pressing.
struct HotKeyRecording: Equatable {
    enum Step: Equatable { case continues, cancelled, done(HotKey) }

    /// Modifiers down now.
    private(set) var held: NSEvent.ModifierFlags = []
    /// Other keys down now.
    private(set) var down: Set<UInt16> = []
    private(set) var candidate: HotKey?

    /// What to show while it's going on.
    var keys: [String] {
        if let candidate, !down.isEmpty || held.isEmpty || held.isSubset(of: candidate.flags) { return candidate.keys }
        return HotKey.symbols(held)
    }

    mutating func keyDown(_ code: UInt16, _ flags: NSEvent.ModifierFlags, isRepeat: Bool = false) -> Step {
        let flags = flags.intersection(HotKey.kept)
        held = flags
        if isRepeat { return .continues }
        // Esc on its own is the way out; with modifiers it's a key like any other.
        if Int(code) == kVK_Escape, flags.isEmpty { return .cancelled }
        down.insert(code)
        candidate = HotKey(keyCode: code, modifiers: flags)
        return .continues
    }

    mutating func keyUp(_ code: UInt16) -> Step {
        down.remove(code)
        return finished
    }

    mutating func flagsChanged(_ flags: NSEvent.ModifierFlags) -> Step {
        held = flags.intersection(HotKey.kept)
        // macOS keeps back the key-up of a key let go before ⌘.
        if held.isEmpty, candidate?.flags.isEmpty == false { down = [] }
        return finished
    }

    private var finished: Step {
        guard let candidate, held.isEmpty, down.isEmpty else { return .continues }
        return .done(candidate)
    }
}

/// The shortcut, and a button that listens for a new one.
struct HotKeyRecorder: View {
    let key: HotKey?
    /// Takes the new shortcut, or nil to have none. Returns what's wrong with it, if anything.
    let set: (HotKey?) -> String?
    /// Recording: the shortcut itself mustn't go off meanwhile.
    let listening: (Bool) -> Void

    @State private var recording: HotKeyRecording?
    @State private var monitor: Any?
    @State private var problem: String?
    @State private var resign: Any?

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 8) {
                if let recording {
                    if recording.keys.isEmpty { Text("Press the keys…").foregroundStyle(.secondary) } else { KeyCaps(keys: recording.keys, live: true) }
                    Button("Cancel", action: stop).help("Keep the shortcut as it was (Esc)")
                } else {
                    if let key {
                        KeyCaps(keys: key.keys).accessibilityLabel(key.spoken)
                        Button { problem = set(nil) } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tertiary)
                            .help("Remove the Shortcut")
                            .accessibilityLabel("Remove the Shortcut")
                    }
                    Button(key == nil ? "Record Shortcut" : "Record…", action: start)
                }
            }
            .frame(minHeight: 22)
            if let note {
                Text(note.text)
                    .font(.subheadline)
                    .foregroundStyle(note.warning ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    .multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onDisappear(perform: stop)
    }

    private var note: (text: String, warning: Bool)? {
        if let recording {
            if recording.candidate != nil { return (String(localized: "Let go to use it."), false) }
            return (recording.keys.isEmpty ? String(localized: "Esc cancels.") : String(localized: "Now press a key."), false)
        }
        return problem.map { ($0, true) }
    }

    private func start() {
        guard monitor == nil else { return }
        problem = nil
        recording = HotKeyRecording()
        listening(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
            MainActor.assumeIsolated { take(event) }
            return nil
        }
        // Looking at another window means you've moved on.
        resign = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { stop() }
        }
    }

    private func take(_ event: NSEvent) {
        guard var now = recording else { return }
        let step: HotKeyRecording.Step = switch event.type {
        case .keyDown: now.keyDown(event.keyCode, event.modifierFlags, isRepeat: event.isARepeat)
        case .keyUp: now.keyUp(event.keyCode)
        default: now.flagsChanged(event.modifierFlags)
        }
        recording = now
        switch step {
        case .continues: break
        case .cancelled: stop()
        case .done(let key):
            stop()
            problem = key == self.key ? nil : key.problem ?? set(key)
        }
    }

    private func stop() {
        guard monitor != nil else { return }
        monitor.map(NSEvent.removeMonitor)
        resign.map(NotificationCenter.default.removeObserver)
        monitor = nil
        resign = nil
        recording = nil
        listening(false)
    }
}

struct KeyCaps: View {
    let keys: [String]
    var live = false

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                Text(key)
                    .font(.system(size: 12, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
                    .fixedSize()
                    .padding(.horizontal, 5)
                    .frame(minWidth: 22, minHeight: 20)
                    .background(live ? AnyShapeStyle(Color.accentColor.opacity(0.22)) : AnyShapeStyle(.fill.tertiary), in: .rect(cornerRadius: 5))
                    .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(live ? AnyShapeStyle(Color.accentColor.opacity(0.6)) : AnyShapeStyle(.separator)) }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(keys.joined(separator: " "))
    }
}
