import AppKit
import Foundation
import UserNotifications

/// Tells you about replies while you're looking elsewhere. Swapped out in tests and previews.
public protocol Notifier: AnyObject {
    /// `id` identifies the chat: a newer notification for it replaces the older one.
    func post(id: String, title: String, body: String, selection: SidebarItem)
    func clear(id: String)
    func setBadge(_ count: Int)
}

/// Notification Centre and the Dock badge. Only works in a real .app bundle.
public final class SystemNotifier: NSObject, Notifier, UNUserNotificationCenterDelegate {
    private let center: UNUserNotificationCenter
    private let open: (SidebarItem) -> Void
    private var authorized: Bool?

    /// nil when there's no bundle to post for (`swift run`), where the system API traps.
    public init?(open: @escaping (SidebarItem) -> Void) {
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        self.open = open
        // Only now: asked for outside an app, it raises an exception rather than returning.
        center = UNUserNotificationCenter.current()
        super.init()
        center.delegate = self
    }

    public func post(id: String, title: String, body: String, selection: SidebarItem) {
        Task {
            // Asked the first time there's something to tell, not at launch.
            if authorized == nil { authorized = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false }
            guard authorized == true else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.threadIdentifier = id
            if let data = try? JSONEncoder().encode(selection) { content.userInfo = ["item": data.base64EncodedString()] }
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
    }

    public func clear(id: String) { center.removeDeliveredNotifications(withIdentifiers: [id]) }

    public func setBadge(_ count: Int) {
        NSApp?.dockTile.badgeLabel = count == 0 ? nil : count > 99 ? "99+" : "\(count)"
    }

    nonisolated public func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let raw = response.notification.request.content.userInfo["item"] as? String
        guard let data = raw.flatMap({ Data(base64Encoded: $0) }) else { return }
        await MainActor.run {
            guard let item = try? JSONDecoder().decode(SidebarItem.self, from: data) else { return }
            NSApp?.activate()
            NSApp?.windows.first { $0.canBecomeMain }?.makeKeyAndOrderFront(nil)
            open(item)
        }
    }

    // The chat on screen never posts one, so anything that arrives while active is for another chat.
    nonisolated public func userNotificationCenter(_ center: UNUserNotificationCenter,
                                                   willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .sound]
    }
}
