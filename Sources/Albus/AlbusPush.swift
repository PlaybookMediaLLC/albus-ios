import CoreFoundation
import Foundation

/// Helpers for formatting APNs tokens and parsing/routing Albus v1 push notification payloads.
public enum AlbusPush {
    private static let candidatePaths: [[String]] = [
        [],
        ["data"],
        ["userInfo"],
        ["notification", "data"],
        ["request", "content", "data"],
        ["notification", "request", "content", "data"],
    ]

    /// Formats the raw APNs `deviceToken: Data` delivered to `AppDelegate` as lowercase hex.
    public static func hexToken(from deviceToken: Data) -> String {
        deviceToken.map { String(format: "%02x", $0) }.joined()
    }

    /// Extracts and validates an Albus / Quills v1 push payload from APNs, FCM, or nested wrappers.
    public static func parse(_ userInfo: [AnyHashable: Any]) -> AlbusPushPayload? {
        let root = normalizeDictionary(userInfo)
        for path in candidatePaths {
            guard let candidate = digDictionary(root, path: path) else { continue }
            if let parsed = parseAPNsShape(candidate) ?? parseFCMShape(candidate) {
                return parsed
            }
        }
        return nil
    }

    /// Returns `true` when the push notification payload originated from Albus / Quills.
    public static func isAlbusPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        parse(userInfo) != nil
    }

    /// Case-insensitive workspace match against either the configured workspace or canonical slug.
    public static func matchesWorkspace(
        _ payloadWorkspace: String,
        configured: String?,
        resolvedSlug: String?
    ) -> Bool {
        let needle = payloadWorkspace.lowercased()
        if let configured, !configured.isEmpty, configured.lowercased() == needle {
            return true
        }
        if let resolvedSlug, !resolvedSlug.isEmpty, resolvedSlug.lowercased() == needle {
            return true
        }
        let hasConfigured = configured.map { !$0.isEmpty } ?? false
        let hasSlug = resolvedSlug.map { !$0.isEmpty } ?? false
        return !hasConfigured && !hasSlug
    }

    /// Returns `false` to suppress foreground OS banners when the messenger is already open on
    /// the same conversation, and `true` otherwise.
    public static func shouldShowForeground(
        _ payload: AlbusPushPayload,
        isOpen: Bool,
        activeConversationId: String?,
        workspace: String?,
        workspaceSlug: String?
    ) -> Bool {
        guard isOpen else { return true }
        guard matchesWorkspace(payload.workspace, configured: workspace, resolvedSlug: workspaceSlug) else {
            return true
        }
        if let activeConversationId,
           !activeConversationId.isEmpty,
           activeConversationId != payload.conversationId
        {
            return true
        }
        return false
    }

    /// Returns `false` to suppress foreground OS banners when the messenger is already open on
    /// the same conversation, and `true` otherwise.
    public static func shouldShowForeground(
        _ userInfo: [AnyHashable: Any],
        isOpen: Bool,
        activeConversationId: String?,
        workspace: String?,
        workspaceSlug: String?
    ) -> Bool {
        guard let parsed = parse(userInfo) else { return true }
        return shouldShowForeground(
            parsed,
            isOpen: isOpen,
            activeConversationId: activeConversationId,
            workspace: workspace,
            workspaceSlug: workspaceSlug
        )
    }

    // MARK: - Private Parsing Helpers

    private static func normalizeDictionary(_ raw: [AnyHashable: Any]) -> [String: Any] {
        var result: [String: Any] = [:]
        result.reserveCapacity(raw.count)
        for (key, value) in raw {
            guard let stringKey = key as? String else { continue }
            result[stringKey] = value
        }
        return result
    }

    private static func asDictionary(_ value: Any?) -> [String: Any]? {
        if let dict = value as? [String: Any] {
            return dict
        }
        if let dict = value as? [AnyHashable: Any] {
            return normalizeDictionary(dict)
        }
        return nil
    }

    private static func digDictionary(_ root: [String: Any], path: [String]) -> [String: Any]? {
        var current: [String: Any] = root
        for key in path {
            guard let next = asDictionary(current[key]) else { return nil }
            current = next
        }
        return current
    }

    private static func isVersionOne(_ value: Any?) -> Bool {
        guard let value else { return false }
        // Check exact Swift Bool type rather than `value is Bool` because on Darwin Foundation
        // `NSNumber(value: 1) is Bool` evaluates to `true`.
        if type(of: value) == Bool.self { return false }
        if let str = value as? String {
            return str == "1"
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return false
            }
            return number.doubleValue == 1.0 && number.intValue == 1
        }
        if let intVal = value as? Int {
            return intVal == 1
        }
        return false
    }

    private static func asSafeId(_ value: Any?) -> String? {
        guard let str = value as? String, AlbusOrigin.isSafeIdentifier(str) else {
            return nil
        }
        return str
    }

    private static func parseAPNsShape(_ raw: [String: Any]) -> AlbusPushPayload? {
        guard let quills = asDictionary(raw["quills"]),
              isVersionOne(quills["v"]),
              let workspace = asSafeId(quills["workspace"]),
              let conversationId = asSafeId(quills["conversationId"]),
              let messageId = asSafeId(quills["messageId"])
        else {
            return nil
        }
        return AlbusPushPayload(
            v: 1,
            workspace: workspace,
            conversationId: conversationId,
            messageId: messageId
        )
    }

    private static func parseFCMShape(_ raw: [String: Any]) -> AlbusPushPayload? {
        guard isVersionOne(raw["quills_v"]),
              let workspace = asSafeId(raw["workspace"]),
              let conversationId = asSafeId(raw["conversation_id"]),
              let messageId = asSafeId(raw["message_id"])
        else {
            return nil
        }
        return AlbusPushPayload(
            v: 1,
            workspace: workspace,
            conversationId: conversationId,
            messageId: messageId
        )
    }
}
