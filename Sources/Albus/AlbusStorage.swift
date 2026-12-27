import Foundation
import Security

/// Pluggable key-value storage protocol for persisting Albus sessions and push device tokens.
public protocol AlbusSessionStorage: Sendable {
    func getItem(_ key: String) -> String?
    func setItem(_ key: String, value: String)
    func removeItem(_ key: String)
}

/// Thread-safe in-memory storage adapter (ideal for unit tests and ephemeral sessions).
public final class InMemorySessionStorage: AlbusSessionStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    public init() {}

    public func getItem(_ key: String) -> String? {
        lock.withLock { values[key] }
    }

    public func setItem(_ key: String, value: String) {
        lock.withLock { values[key] = value }
    }

    public func removeItem(_ key: String) {
        _ = lock.withLock { values.removeValue(forKey: key) }
    }
}

/// Keychain-backed persistent storage using `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`.
public final class KeychainSessionStorage: AlbusSessionStorage, @unchecked Sendable {
    public let service: String
    public let accessGroup: String?
    private let lock = NSLock()

    public init(
        service: String = "com.playbookmedia.albus.sdk",
        accessGroup: String? = nil
    ) {
        self.service = service
        self.accessGroup = accessGroup
    }

    private func baseQuery(for key: String) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: key,
        ]
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    public func getItem(_ key: String) -> String? {
        lock.withLock {
            var query = baseQuery(for: key)
            query[kSecReturnData as String] = kCFBooleanTrue
            query[kSecMatchLimit as String] = kSecMatchLimitOne

            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            guard status == errSecSuccess, let data = result as? Data else {
                return nil
            }
            return String(data: data, encoding: .utf8)
        }
    }

    public func setItem(_ key: String, value: String) {
        guard let data = value.data(using: .utf8) else { return }

        lock.withLock {
            var addQuery = baseQuery(for: key)
            addQuery[kSecValueData as String] = data
            addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

            let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
            if addStatus == errSecDuplicateItem {
                let searchQuery = baseQuery(for: key)
                let attributesToUpdate: [String: Any] = [
                    kSecValueData as String: data,
                    kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
                ]
                let updateStatus = SecItemUpdate(searchQuery as CFDictionary, attributesToUpdate as CFDictionary)
                if updateStatus != errSecSuccess {
                    SecItemDelete(searchQuery as CFDictionary)
                    _ = SecItemAdd(addQuery as CFDictionary, nil)
                }
            }
        }
    }

    public func removeItem(_ key: String) {
        lock.withLock {
            let query = baseQuery(for: key)
            SecItemDelete(query as CFDictionary)
        }
    }
}

/// Scoped persistent store for the active widget session and registered APNs device.
///
/// Storage keys are namespaced by `albus:ios:v1:<origin>:<workspace>`. Anonymous sessions expire
/// and are evicted after 7 days (`7 * 24 * 60 * 60` seconds).
public final class AlbusSessionStore: Sendable {
    /// 7-day TTL for anonymous sessions (`7 * 24 * 60 * 60` seconds).
    public static let anonymousSessionTTL: TimeInterval = 7 * 24 * 60 * 60

    public let storage: any AlbusSessionStorage
    public let sessionKey: String
    public let pushKey: String
    private let now: @Sendable () -> Date

    public static func scopePrefix(origin: String, workspace: String) -> String {
        "albus:ios:v1:\(origin):\(workspace)"
    }

    public static func sessionStorageKey(origin: String, workspace: String) -> String {
        "\(scopePrefix(origin: origin, workspace: workspace)):session"
    }

    public static func pushStorageKey(origin: String, workspace: String) -> String {
        "\(scopePrefix(origin: origin, workspace: workspace)):push"
    }

    public init(
        storage: any AlbusSessionStorage,
        origin: String,
        workspace: String,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.storage = storage
        self.sessionKey = Self.sessionStorageKey(origin: origin, workspace: workspace)
        self.pushKey = Self.pushStorageKey(origin: origin, workspace: workspace)
        self.now = now
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }

    /// Loads the stored session, evicting anonymous sessions older than 7 days.
    public func loadSession() -> AlbusStoredSession? {
        guard let raw = storage.getItem(sessionKey),
              let data = raw.data(using: .utf8),
              let parsed = try? makeDecoder().decode(AlbusStoredSession.self, from: data)
        else {
            return nil
        }

        guard !parsed.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        if !parsed.identified && now().timeIntervalSince(parsed.savedAt) > Self.anonymousSessionTTL {
            storage.removeItem(sessionKey)
            return nil
        }

        return parsed
    }

    public func saveSession(_ record: AlbusStoredSession) {
        guard let data = try? makeEncoder().encode(record),
              let raw = String(data: data, encoding: .utf8)
        else {
            return
        }
        storage.setItem(sessionKey, value: raw)
    }

    public func clearSession() {
        storage.removeItem(sessionKey)
    }

    public func loadPush() -> AlbusStoredPushRecord? {
        guard let raw = storage.getItem(pushKey),
              let data = raw.data(using: .utf8),
              let parsed = try? makeDecoder().decode(AlbusStoredPushRecord.self, from: data)
        else {
            return nil
        }

        guard !parsed.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              parsed.provider == "apns" || parsed.provider == "fcm",
              !parsed.appId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return nil
        }

        return parsed
    }

    public func savePush(_ record: AlbusStoredPushRecord) {
        guard let data = try? makeEncoder().encode(record),
              let raw = String(data: data, encoding: .utf8)
        else {
            return
        }
        storage.setItem(pushKey, value: raw)
    }

    public func clearPush() {
        storage.removeItem(pushKey)
    }
}
