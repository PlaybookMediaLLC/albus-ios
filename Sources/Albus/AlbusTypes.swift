import Foundation

/// Destinations inside the Albus in-app messenger.
public enum AlbusView: String, Codable, Sendable, CaseIterable, Equatable {
    case home = "home"
    case newPost = "new-post"
    case changelog = "changelog"
    case help = "help"
    case chat = "chat"
    case messages = "messages"
    case tickets = "tickets"
    case notifications = "notifications"
}

/// Color theme override for the embedded Albus messenger.
public enum AlbusTheme: String, Codable, Sendable, CaseIterable, Equatable {
    case auto = "auto"
    case light = "light"
    case dark = "dark"
}

/// Widget feature preset.
public enum AlbusMode: String, Codable, Sendable, CaseIterable, Equatable {
    case full = "full"
    case support = "support"
}

/// APNs push notification delivery environment.
public enum AlbusPushEnvironment: String, Codable, Sendable, CaseIterable, Equatable {
    case production = "production"
    case sandbox = "sandbox"
}

/// Configuration used to initialize the Albus iOS SDK.
public struct AlbusConfiguration: Sendable {
    /// Base URL of your Kaneo / Quills instance (e.g. `"https://support.acme.com"`).
    public let instanceUrl: String
    /// Workspace ID or slug.
    public let workspace: String
    /// Optional custom widget reverse-proxy base URL.
    public let baseUrl: String?
    /// Optional BCP-47 locale tag (e.g. `"en"`, `"fr"`, `"pt-BR"`).
    public let locale: String?
    /// Optional theme override.
    public let theme: AlbusTheme?
    /// Optional support product slug.
    public let product: String?
    /// Full widget or support-only preset.
    public let mode: AlbusMode?
    /// Persistent key-value session storage (defaults to `KeychainSessionStorage` when `nil`).
    public let storage: (any AlbusSessionStorage)?
    /// Optional custom `URLSession` (useful for tests or custom networking policies).
    public let urlSession: URLSession?
    /// Enables PII-free diagnostic logging (tokens, keys, and secrets are always scrubbed).
    public let debug: Bool
    /// Optional custom debug log sink (receives scrubbed message and metadata).
    public let debugLogger: (@Sendable (String, [String: String]) -> Void)?
    /// Optional override for opening external `http(s)` links from the messenger WebView.
    public let onOpenExternalURL: (@MainActor @Sendable (URL) -> Void)?

    public init(
        instanceUrl: String,
        workspace: String,
        baseUrl: String? = nil,
        locale: String? = nil,
        theme: AlbusTheme? = nil,
        product: String? = nil,
        mode: AlbusMode? = nil,
        storage: (any AlbusSessionStorage)? = nil,
        urlSession: URLSession? = nil,
        debug: Bool = false,
        debugLogger: (@Sendable (String, [String: String]) -> Void)? = nil,
        onOpenExternalURL: (@MainActor @Sendable (URL) -> Void)? = nil
    ) {
        self.instanceUrl = instanceUrl
        self.workspace = workspace
        self.baseUrl = baseUrl
        self.locale = locale
        self.theme = theme
        self.product = product
        self.mode = mode
        self.storage = storage
        self.urlSession = urlSession
        self.debug = debug
        self.debugLogger = debugLogger
        self.onOpenExternalURL = onOpenExternalURL
    }
}

/// Deep-link and presentation options for opening the Albus messenger.
public struct AlbusPresentOptions: Codable, Sendable, Equatable {
    public var view: AlbusView?
    public var conversationId: String?
    public var articleId: String?
    public var postId: String?
    public var entryId: String?
    public var query: String?

    public init(
        view: AlbusView? = nil,
        conversationId: String? = nil,
        articleId: String? = nil,
        postId: String? = nil,
        entryId: String? = nil,
        query: String? = nil
    ) {
        self.view = view
        self.conversationId = conversationId
        self.articleId = articleId
        self.postId = postId
        self.entryId = entryId
        self.query = query
    }
}

/// Identified customer profile returned by the widget API.
public struct AlbusUser: Codable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let email: String
    public let avatarUrl: String?

    public init(
        id: String,
        name: String,
        email: String,
        avatarUrl: String? = nil
    ) {
        self.id = id
        self.name = name
        self.email = email
        self.avatarUrl = avatarUrl
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case email
        case avatarUrl
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.email = try container.decodeIfPresent(String.self, forKey: .email) ?? ""
        self.avatarUrl = try container.decodeIfPresent(String.self, forKey: .avatarUrl)
    }
}

/// Outcome of `identify(ssoToken:)`.
public struct AlbusIdentifyResult: Sendable, Equatable {
    public let success: Bool
    public let user: AlbusUser?
    public let error: String?

    public init(success: Bool, user: AlbusUser?, error: String? = nil) {
        self.success = success
        self.user = user
        self.error = error
    }
}

/// Server response for customer push device registration.
public struct AlbusPushRegistrationResult: Codable, Sendable, Equatable {
    public let registered: Bool
    public let pushConfigured: Bool

    public init(registered: Bool, pushConfigured: Bool) {
        self.registered = registered
        self.pushConfigured = pushConfigured
    }
}

/// Validated v1 Albus / Quills customer push notification payload.
public struct AlbusPushPayload: Codable, Sendable, Equatable {
    public let v: Int
    public let workspace: String
    public let conversationId: String
    public let messageId: String

    public init(
        v: Int = 1,
        workspace: String,
        conversationId: String,
        messageId: String
    ) {
        self.v = v
        self.workspace = workspace
        self.conversationId = conversationId
        self.messageId = messageId
    }
}

/// Event channels emitted by `AlbusClient`.
public enum AlbusEventName: String, Sendable, Hashable, CaseIterable {
    case ready
    case open
    case close
    case unread
    case identify
    case error
}

/// Typed events emitted by the Albus SDK.
public enum AlbusEvent: Sendable, Equatable {
    case ready
    case open(AlbusPresentOptions)
    case close
    case unread(count: Int)
    case identify(success: Bool, user: AlbusUser?, anonymous: Bool, error: String?)
    case error(code: String, message: String)

    public var name: AlbusEventName {
        switch self {
        case .ready:
            return .ready
        case .open:
            return .open
        case .close:
            return .close
        case .unread:
            return .unread
        case .identify:
            return .identify
        case .error:
            return .error
        }
    }
}

/// Errors thrown by the Albus SDK.
public enum AlbusError: Error, LocalizedError, Sendable, Equatable {
    case notConfigured
    case invalidConfiguration(String)
    case invalidPushToken(String)
    case sessionExpired
    case rateLimited(retryAfter: TimeInterval, message: String)
    case httpError(statusCode: Int, message: String)
    case networkError(String)
    case decodingError(String)

    public var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "Albus: call Albus.configure(_:) first"
        case .invalidConfiguration(let detail):
            return "Albus: invalid configuration — \(detail)"
        case .invalidPushToken(let detail):
            return "Albus: \(detail)"
        case .sessionExpired:
            return "Identified session expired; call identify(ssoToken:) with a fresh ssoToken"
        case .rateLimited(_, let message):
            return message
        case .httpError(let statusCode, let message):
            return message.isEmpty ? "Request failed (\(statusCode))" : message
        case .networkError(let message):
            return message
        case .decodingError(let message):
            return message
        }
    }
}

/// Cancellable handle returned when subscribing to SDK events.
public final class AlbusSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var onCancel: (@Sendable () -> Void)?

    public init(onCancel: @escaping @Sendable () -> Void) {
        self.onCancel = onCancel
    }

    /// Cancels the subscription. Safe to call multiple times from any thread.
    public func cancel() {
        let handler: (@Sendable () -> Void)? = lock.withLock {
            let current = onCancel
            onCancel = nil
            return current
        }
        handler?()
    }
}

/// Persisted widget session record stored in Keychain or custom session storage.
public struct AlbusStoredSession: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let token: String
    public let identified: Bool
    public let user: AlbusUser?
    public let savedAt: Date

    public init(
        token: String,
        identified: Bool,
        user: AlbusUser?,
        savedAt: Date = Date()
    ) {
        self.token = token
        self.identified = identified
        self.user = user
        self.savedAt = savedAt
    }

    public var description: String {
        "AlbusStoredSession(token: [REDACTED], identified: \(identified), user: \(user != nil ? "present" : "nil"), savedAt: \(savedAt))"
    }

    public var debugDescription: String {
        description
    }
}

/// Persisted APNs push device registration record.
public struct AlbusStoredPushRecord: Codable, Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let token: String
    public let provider: String
    public let appId: String
    public let environment: AlbusPushEnvironment

    public init(
        token: String,
        provider: String = "apns",
        appId: String,
        environment: AlbusPushEnvironment = .production
    ) {
        self.token = token
        self.provider = provider
        self.appId = appId
        self.environment = environment
    }

    public var description: String {
        "AlbusStoredPushRecord(token: [REDACTED], provider: \(provider), appId: \(appId), environment: \(environment.rawValue))"
    }

    public var debugDescription: String {
        description
    }
}

/// Immutable snapshot of current messenger UI and session state.
public struct AlbusMessengerSnapshot: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible {
    public let configured: Bool
    public let visible: Bool
    public let presentOptions: AlbusPresentOptions?
    public let unreadCount: Int
    public let url: URL?
    public let instanceOrigin: String?
    public let session: AlbusStoredSession?

    public init(
        configured: Bool,
        visible: Bool,
        presentOptions: AlbusPresentOptions?,
        unreadCount: Int,
        url: URL?,
        instanceOrigin: String?,
        session: AlbusStoredSession?
    ) {
        self.configured = configured
        self.visible = visible
        self.presentOptions = presentOptions
        self.unreadCount = unreadCount
        self.url = url
        self.instanceOrigin = instanceOrigin
        self.session = session
    }

    public var description: String {
        "AlbusMessengerSnapshot(configured: \(configured), visible: \(visible), presentOptions: \(String(describing: presentOptions)), unreadCount: \(unreadCount), url: \(String(describing: url)), instanceOrigin: \(String(describing: instanceOrigin)), session: \(session.map(\.description) ?? "nil"))"
    }

    public var debugDescription: String {
        description
    }
}
