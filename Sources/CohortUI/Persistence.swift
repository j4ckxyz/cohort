import Foundation
import HermesKit
import LocalAuthentication
import Security

/// A username and password sign-in to a Hermes gateway, shared by every bot on it. Cohort keeps the
/// session the server gave it (in the `SecretStore`, under `id`), never the password.
public struct GatewaySignIn: Codable, Hashable, Sendable {
    public var id: UUID
    public var username: String

    public init(id: UUID = UUID(), username: String) {
        self.id = id
        self.username = username
    }
}

/// One configured agent: a Hermes profile on a gateway, or reachable at an API server.
public struct AgentAccount: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var endpoint: HermesEndpoint
    /// User-chosen name; when nil the server's profile/model name is used.
    public var customName: String?
    public var pinned: Bool
    public var addedAt: Date
    /// Avatar palette slot, chosen on add so agents never share a colour. Optional for old files.
    public var colorIndex: Int?
    /// How it's reached through the gateway; nil for an API key.
    public var signIn: GatewaySignIn?

    public init(id: UUID = UUID(), endpoint: HermesEndpoint, customName: String? = nil, pinned: Bool = false, signIn: GatewaySignIn? = nil) {
        self.id = id
        self.endpoint = endpoint
        self.customName = customName
        self.pinned = pinned
        self.addedAt = .now
        self.signIn = signIn
    }
}

/// Where API keys and gateway sessions live. Keychain in the app; in-memory for headless tooling.
public protocol SecretStore: AnyObject {
    func key(for id: UUID) -> String?
    func setKey(_ key: String, for id: UUID)
    func removeKey(for id: UUID)
}

public final class KeychainSecretStore: SecretStore {
    private let service: String

    public init(service: String = (Bundle.main.bundleIdentifier ?? "app.cohort.mac") + ".agent-keys") {
        self.service = service
    }

    private func query(_ id: UUID) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: id.uuidString]
    }

    public func key(for id: UUID) -> String? {
        var q = query(id)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public func setKey(_ key: String, for id: UUID) {
        let data = Data(key.utf8)
        let status = SecItemUpdate(query(id) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var q = query(id)
            q[kSecValueData as String] = data
            q[kSecAttrLabel as String] = "Cohort — Hermes sign-in"
            q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(q as CFDictionary, nil)
        }
    }

    public func removeKey(for id: UUID) {
        SecItemDelete(query(id) as CFDictionary)
    }

    /// Read a key only if macOS will hand it over without asking for your password.
    func keyWithoutPrompting(for id: UUID) -> String? {
        withoutKeychainUI {
            var q = query(id)
            q[kSecReturnData as String] = true
            q[kSecMatchLimit as String] = kSecMatchLimitOne
            q[kSecUseAuthenticationContext as String] = Self.silentContext
            var out: CFTypeRef?
            guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let data = out as? Data else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }

    func removeKeyWithoutPrompting(for id: UUID) {
        withoutKeychainUI {
            var q = query(id)
            q[kSecUseAuthenticationContext as String] = Self.silentContext
            SecItemDelete(q as CFDictionary)
        }
    }

    private static var silentContext: LAContext {
        let context = LAContext()
        context.interactionNotAllowed = true
        return context
    }
}

/// Keys for builds that macOS can't recognise from one build to the next.
///
/// The login keychain trusts an app by its code signature. Without an Apple developer team (local
/// and ad-hoc builds), that signature is a hash of the exact build, so every rebuild of Cohort
/// looked like a new app and macOS asked for your login password before handing over the keys.
/// For those builds the keys live in Cohort's own sandbox container instead: a file only your
/// account can read (0600), excluded from backups, inside a container macOS shields from other
/// apps (they have to ask you before reading another app's data). Team-signed builds use the
/// keychain (see `SecretStorage.live`).
public final class ContainerSecretStore: SecretStore {
    private let url: URL
    private var keys: [String: String]
    /// Keys saved by earlier builds, moved over the first time each one is needed, but only if
    /// the keychain allows it without a prompt.
    private let legacy: KeychainSecretStore?

    public init(url: URL, legacy: KeychainSecretStore? = nil) {
        self.url = url
        self.legacy = legacy
        self.keys = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    public func key(for id: UUID) -> String? {
        if let key = keys[id.uuidString] { return key }
        guard let legacy, let key = legacy.keyWithoutPrompting(for: id) else { return nil }
        keys[id.uuidString] = key
        save()
        legacy.removeKeyWithoutPrompting(for: id)
        return key
    }

    public func setKey(_ key: String, for id: UUID) {
        keys[id.uuidString] = key
        save()
    }

    public func removeKey(for id: UUID) {
        keys[id.uuidString] = nil
        save()
        legacy?.removeKeyWithoutPrompting(for: id)
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(keys) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) {
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        try? data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        var u = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? u.setResourceValues(values)
    }
}

/// Picks where API keys are kept for this build.
public enum SecretStorage {
    public static func live(directory: URL?) -> SecretStore {
        if CodeIdentity.teamID != nil { return KeychainSecretStore() }
        guard let directory else { return InMemorySecretStore() }
        return ContainerSecretStore(url: directory.appending(path: "credentials.json"), legacy: KeychainSecretStore())
    }
}

enum CodeIdentity {
    /// The Apple developer team that signed this copy of Cohort, if any.
    static let teamID: String? = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dict = info as? [String: Any] else { return nil }
        return dict[kSecCodeInfoTeamIdentifier as String] as? String
    }()
}

/// Run `body` with the file-based keychain's password dialogs switched off, so a read that would
/// need your password fails quietly instead. (The switch is old API, reached through a protocol so
/// the deprecation doesn't leak into every build.)
private func withoutKeychainUI<T>(_ body: () -> T) -> T {
    let legacy: LegacyKeychainUI = LegacyKeychain()
    legacy.setInteractionAllowed(false)
    defer { legacy.setInteractionAllowed(true) }
    return body()
}

private protocol LegacyKeychainUI { func setInteractionAllowed(_ allowed: Bool) }
private struct LegacyKeychain: LegacyKeychainUI {
    @available(macOS, deprecated: 10.10)
    func setInteractionAllowed(_ allowed: Bool) { SecKeychainSetUserInteractionAllowed(allowed) }
}

public final class InMemorySecretStore: SecretStore {
    private var keys: [UUID: String] = [:]
    public init() {}
    public func key(for id: UUID) -> String? { keys[id] }
    public func setKey(_ key: String, for id: UUID) { keys[id] = key }
    public func removeKey(for id: UUID) { keys[id] = nil }
}

/// Non-secret app data: the agent list, avatars and read markers, in Application Support.
public final class AccountStore {
    public let directory: URL?

    /// `directory == nil` keeps everything in memory (snapshot tool, previews).
    public init(directory: URL?) {
        self.directory = directory
        if let directory { try? FileManager.default.createDirectory(at: directory.appending(path: "Avatars"), withIntermediateDirectories: true) }
    }

    public static func applicationSupport() -> AccountStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return AccountStore(directory: base.appending(path: Bundle.main.bundleIdentifier ?? "Cohort"))
    }

    private var accountsURL: URL? { directory?.appending(path: "agents.json") }

    /// What went wrong reading the agent list, if anything, for telling the user.
    public private(set) var loadProblem: String?
    /// The list on disk couldn't be read or copied aside: writing would destroy it.
    private var keepFile = false

    /// The saved agents. Entries that can't be read are skipped, after copying the file aside.
    public func loadAccounts() -> [AgentAccount] {
        loadProblem = nil
        keepFile = false
        guard let url = accountsURL, FileManager.default.fileExists(atPath: url.path) else { return [] }
        guard let data = try? Data(contentsOf: url) else {
            keepFile = true
            loadProblem = "Cohort’s list of agents (\(url.lastPathComponent)) couldn’t be opened. Changes won’t be saved until it can, so nothing is lost."
            return []
        }
        if let accounts = try? JSONDecoder().decode([AgentAccount].self, from: data) { return accounts }
        struct Maybe: Decodable {
            var account: AgentAccount?
            init(from decoder: Decoder) throws { account = try? AgentAccount(from: decoder) }
        }
        let readable = ((try? JSONDecoder().decode([Maybe].self, from: data)) ?? []).compactMap(\.account)
        let stamp = Date.now.formatted(.verbatim("\(year: .defaultDigits)\(month: .twoDigits)\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits)",
                                                 timeZone: .current, calendar: .init(identifier: .gregorian)))
        let backup = url.deletingLastPathComponent().appending(path: "agents-unreadable-\(stamp).json")
        do {
            try data.write(to: backup)
            loadProblem = "Cohort’s list of agents was damaged. \(readable.isEmpty ? "None of it could be read" : "\(readable.count) could be read"). The original is kept as \(backup.lastPathComponent)."
        } catch {
            keepFile = true
            loadProblem = "Cohort’s list of agents was damaged and couldn’t be backed up. Changes won’t be saved, so nothing is overwritten."
        }
        return readable
    }

    public func saveAccounts(_ accounts: [AgentAccount]) {
        guard !keepFile, let url = accountsURL, let data = try? JSONEncoder().encode(accounts) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public func avatarURL(for id: UUID) -> URL? { directory?.appending(path: "Avatars/\(id.uuidString).png") }
}
