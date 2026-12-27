import Foundation

/// Shared URL origin and identifier validation helpers matching the `/widget/native` contract.
public enum AlbusOrigin {
    private static let safeIdentifierAllowed: CharacterSet = {
        var set = CharacterSet()
        set.insert(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-")
        return set
    }()

    /// Validates identifiers matching `/^[A-Za-z0-9_-]{1,200}$/`.
    public static func isSafeIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 200 else { return false }
        return value.unicodeScalars.allSatisfy { safeIdentifierAllowed.contains($0) }
    }

    /// Computes canonical Web origin (`scheme://host[:non-default-port]`) for `http`/`https` URLs.
    public static func canonicalOrigin(for url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              let rawScheme = components.scheme?.lowercased(),
              rawScheme == "http" || rawScheme == "https",
              let rawHost = components.host?.lowercased(),
              !rawHost.isEmpty
        else {
            return nil
        }

        let formattedHost = rawHost.contains(":") && !rawHost.hasPrefix("[") ? "[\(rawHost)]" : rawHost
        if let port = components.port {
            let isDefaultPort = (rawScheme == "http" && port == 80) || (rawScheme == "https" && port == 443)
            if !isDefaultPort {
                return "\(rawScheme)://\(formattedHost):\(port)"
            }
        }
        return "\(rawScheme)://\(formattedHost)"
    }

    /// Builds a canonical origin URL from `WKSecurityOrigin` components (`port == 0` means default port).
    public static func url(
        fromSecurityOriginProtocol proto: String,
        host: String,
        port: Int
    ) -> URL? {
        let scheme = proto.lowercased()
        guard scheme == "http" || scheme == "https" else { return nil }
        let normalizedHost = host.lowercased()
        guard !normalizedHost.isEmpty else { return nil }

        var components = URLComponents()
        components.scheme = scheme
        components.host = normalizedHost
        if port > 0 {
            let isDefaultPort = (scheme == "http" && port == 80) || (scheme == "https" && port == 443)
            if !isDefaultPort {
                components.port = port
            }
        }
        return components.url
    }
}

/// Options used to construct the `/widget/native` WebView URL.
public struct AlbusNativeHostURLOptions: Sendable, Equatable {
    public var locale: String?
    public var theme: AlbusTheme?
    public var product: String?
    public var mode: AlbusMode?
    public var initial: AlbusPresentOptions?

    public init(
        locale: String? = nil,
        theme: AlbusTheme? = nil,
        product: String? = nil,
        mode: AlbusMode? = nil,
        initial: AlbusPresentOptions? = nil
    ) {
        self.locale = locale
        self.theme = theme
        self.product = product
        self.mode = mode
        self.initial = initial
    }
}

/// `URLSession`-backed HTTP client for the public Albus / Quills mobile widget API.
public final class AlbusAPIClient: @unchecked Sendable {
    public static let defaultRetryAfterSeconds: TimeInterval = 5.0
    public static let minRetryAfterSeconds: TimeInterval = 1.0
    public static let maxRetryAfterSeconds: TimeInterval = 300.0
    public static let maxResponseBytes: Int = 1_048_576
    public static let defaultRequestTimeoutSeconds: TimeInterval = 30.0

    private static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }()

    public let instanceOrigin: String
    public let widgetBaseUrl: String
    public let workspace: String
    public let product: String?

    private let session: URLSession
    private let now: @Sendable () -> Date
    private let backoffLock = NSLock()
    private var anonymousBackoffUntil: Date?

    public init(
        configuration: AlbusConfiguration,
        now: @escaping @Sendable () -> Date = { Date() }
    ) throws {
        guard AlbusOrigin.isSafeIdentifier(configuration.workspace) else {
            throw AlbusError.invalidConfiguration("invalid workspace identifier")
        }

        let trimmedInstance = configuration.instanceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsedInstance = URL(string: trimmedInstance),
              let origin = AlbusOrigin.canonicalOrigin(for: parsedInstance)
        else {
            throw AlbusError.invalidConfiguration("instanceUrl must be a valid http:// or https:// URL")
        }

        let instancePath = parsedInstance.path
        let cleanInstance = "\(origin)\(instancePath)".replacingOccurrences(
            of: "/+$",
            with: "",
            options: .regularExpression
        )

        let resolvedWidgetBaseUrl: String
        let resolvedOrigin: String

        if let customBase = configuration.baseUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
           !customBase.isEmpty
        {
            guard let cleanBaseURL = URL(string: cleanInstance),
                  let resolvedURL = URL(string: customBase, relativeTo: cleanBaseURL)?.absoluteURL,
                  let customOrigin = AlbusOrigin.canonicalOrigin(for: resolvedURL)
            else {
                throw AlbusError.invalidConfiguration("baseUrl must be a valid http:// or https:// URL")
            }
            resolvedWidgetBaseUrl = resolvedURL.absoluteString.replacingOccurrences(
                of: "/+$",
                with: "",
                options: .regularExpression
            )
            resolvedOrigin = customOrigin
        } else {
            let encodedWorkspace = configuration.workspace.addingPercentEncoding(
                withAllowedCharacters: .urlPathAllowed
            ) ?? configuration.workspace
            resolvedWidgetBaseUrl = "\(cleanInstance)/api/quills-public/\(encodedWorkspace)/widget"
            resolvedOrigin = origin
        }

        self.instanceOrigin = resolvedOrigin
        self.widgetBaseUrl = resolvedWidgetBaseUrl
        self.workspace = configuration.workspace
        self.product = configuration.product
        self.session = configuration.urlSession ?? Self.defaultSession
        self.now = now
    }

    /// Parses an HTTP `Retry-After` header (numeric seconds or HTTP-date), clamped to `1s...300s`.
    public static func parseRetryAfter(_ header: String?, now: Date = Date()) -> TimeInterval? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }

        if let seconds = Double(raw), seconds.isFinite, seconds >= 0 {
            return min(maxRetryAfterSeconds, max(minRetryAfterSeconds, seconds))
        }

        let formats = [
            "EEE, dd MMM yyyy HH:mm:ss zzz",
            "EEEE, dd-MMM-yy HH:mm:ss zzz",
            "EEE MMM d HH:mm:ss yyyy",
        ]
        for format in formats {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) {
                let delta = date.timeIntervalSince(now)
                return min(maxRetryAfterSeconds, max(minRetryAfterSeconds, delta))
            }
        }
        return nil
    }

    /// Builds `{widgetBaseUrl}/native?...` for the hardened `WKWebView` host page.
    public func nativeHostURL(options: AlbusNativeHostURLOptions = AlbusNativeHostURLOptions()) -> URL {
        guard var components = URLComponents(string: "\(widgetBaseUrl)/native") else {
            return URL(string: "\(widgetBaseUrl)/native")!
        }

        let pairs: [(String, String?)] = [
            ("locale", options.locale),
            ("theme", options.theme?.rawValue),
            ("product", options.product),
            ("mode", options.mode?.rawValue),
            ("view", options.initial?.view?.rawValue),
            ("conversationId", options.initial?.conversationId),
            ("articleId", options.initial?.articleId),
            ("query", options.initial?.query),
        ]

        let queryItems = pairs.compactMap { key, value -> URLQueryItem? in
            guard let value, !value.isEmpty else { return nil }
            return URLQueryItem(name: key, value: value)
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }

        return components.url ?? URL(string: "\(widgetBaseUrl)/native")!
    }

    /// Fetches `/config.json` and extracts the canonical `workspaceSlug`, returning `nil` on error.
    public func fetchWorkspaceSlug() async -> String? {
        do {
            let data = try await sendRawRequest(method: "GET", subpath: "/config.json")
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return nil
            }
            let slug: String?
            if let configObj = obj["config"] as? [String: Any],
               let nested = configObj["workspaceSlug"] as? String
            {
                slug = nested
            } else if let direct = obj["workspaceSlug"] as? String {
                slug = direct
            } else if let workspaceObj = obj["workspace"] as? [String: Any],
                      let nested = workspaceObj["slug"] as? String
            {
                slug = nested
            } else {
                slug = nil
            }

            guard let slug, AlbusOrigin.isSafeIdentifier(slug) else {
                return nil
            }
            return slug
        } catch {
            return nil
        }
    }

    /// Mints an anonymous widget session token while honoring `429 Retry-After` cooldowns.
    public func mintAnonymousSession() async throws -> String {
        let currentNow = now()
        if let retryRemaining = backoffLock.withLock({ () -> TimeInterval? in
            guard let until = anonymousBackoffUntil, currentNow < until else { return nil }
            return until.timeIntervalSince(currentNow)
        }) {
            throw AlbusError.rateLimited(
                retryAfter: retryRemaining,
                message: "Anonymous session creation is rate limited; retry shortly."
            )
        }

        var body: [String: String] = [:]
        if let product, !product.isEmpty {
            body["product"] = product
        }

        do {
            let response: AnonymousSessionResponse = try await sendJSONRequest(
                method: "POST",
                subpath: "/anonymous-session",
                body: body
            )
            backoffLock.withLock { anonymousBackoffUntil = nil }
            return response.sessionToken
        } catch let error as AlbusError {
            if case .rateLimited(let retryAfter, _) = error {
                let until = now().addingTimeInterval(retryAfter)
                backoffLock.withLock { anonymousBackoffUntil = until }
            }
            throw error
        }
    }

    /// Exchanges a backend-signed `ssoToken` for an identified session.
    ///
    /// When an anonymous `previousToken` exists, sends it in **both** the
    /// `Authorization: Bearer <previousToken>` header and the JSON body `{ ssoToken, previousToken }`.
    public func identify(
        ssoToken: String,
        previousToken: String? = nil
    ) async throws -> (token: String, user: AlbusUser) {
        let normalizedPrevious = previousToken?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectivePrevious = (normalizedPrevious?.isEmpty == false) ? normalizedPrevious : nil

        let payload = IdentifyRequestBody(
            ssoToken: ssoToken,
            previousToken: effectivePrevious
        )
        let response: IdentifyResponse = try await sendJSONRequest(
            method: "POST",
            subpath: "/identify",
            token: effectivePrevious,
            body: payload
        )
        return (token: response.sessionToken, user: response.user)
    }

    /// Revokes the active widget bearer session. Errors are swallowed to keep logout resilient.
    public func revokeSession(token: String) async {
        _ = try? await sendRawRequest(method: "DELETE", subpath: "/session", token: token)
    }

    /// Fetches the customer's unread reply count.
    public func getUnreadCount(token: String) async throws -> Int {
        let response: UnreadResponse = try await sendJSONRequest(
            method: "GET",
            subpath: "/unread",
            token: token
        )
        return response.unreadCount ?? 0
    }

    /// Registers an APNs device token for the active widget session.
    public func registerPushDevice(
        token: String,
        deviceToken: String,
        appId: String,
        environment: AlbusPushEnvironment = .production
    ) async throws -> AlbusPushRegistrationResult {
        let payload = RegisterPushDeviceBody(
            token: deviceToken,
            provider: "apns",
            appId: appId,
            environment: environment.rawValue,
            platform: "ios"
        )
        return try await sendJSONRequest(
            method: "POST",
            subpath: "/push-devices",
            token: token,
            body: payload
        )
    }

    /// Unregisters the caller's push device token on sign-out.
    public func unregisterPushDevice(token: String, deviceToken: String) async throws -> Bool {
        let payload = UnregisterPushDeviceBody(token: deviceToken)
        let response: UnregisterPushDeviceResponse = try await sendJSONRequest(
            method: "DELETE",
            subpath: "/push-devices",
            token: token,
            body: payload
        )
        return response.changed
    }

    // MARK: - Private Networking

    private func sendJSONRequest<Response: Decodable>(
        method: String,
        subpath: String,
        token: String? = nil
    ) async throws -> Response {
        let data = try await sendRawRequest(
            method: method,
            subpath: subpath,
            token: token,
            bodyData: nil
        )
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw AlbusError.decodingError("Failed to decode response for \(subpath): \(error.localizedDescription)")
        }
    }

    private func sendJSONRequest<Body: Encodable, Response: Decodable>(
        method: String,
        subpath: String,
        token: String? = nil,
        body: Body
    ) async throws -> Response {
        let bodyData = try JSONEncoder().encode(body)
        let data = try await sendRawRequest(
            method: method,
            subpath: subpath,
            token: token,
            bodyData: bodyData
        )
        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw AlbusError.decodingError("Failed to decode response for \(subpath): \(error.localizedDescription)")
        }
    }

    private func sendRawRequest(
        method: String,
        subpath: String,
        token: String? = nil,
        bodyData: Data? = nil
    ) async throws -> Data {
        guard let url = URL(string: "\(widgetBaseUrl)\(subpath)") else {
            throw AlbusError.invalidConfiguration("Malformed request URL for \(subpath)")
        }

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = Self.defaultRequestTimeoutSeconds
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        if let bodyData {
            request.httpBody = bodyData
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        if let token, !token.isEmpty {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        let data: Data
        let response: URLResponse
        do {
            try Task.checkCancellation()
            (data, response) = try await session.data(for: request)
        } catch {
            throw AlbusError.networkError(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw AlbusError.networkError("Invalid HTTP response")
        }

        if response.expectedContentLength > Int64(Self.maxResponseBytes) || data.count > Self.maxResponseBytes {
            throw AlbusError.networkError(
                "Response exceeds maximum allowed size (\(Self.maxResponseBytes) bytes)"
            )
        }

        guard (200...299).contains(http.statusCode) else {
            let serverMessage = extractErrorMessage(from: data) ?? "Request failed (\(http.statusCode))"
            if http.statusCode == 429 {
                let retryHeader = http.value(forHTTPHeaderField: "Retry-After")
                let retryAfter = Self.parseRetryAfter(retryHeader, now: now()) ?? Self.defaultRetryAfterSeconds
                throw AlbusError.rateLimited(retryAfter: retryAfter, message: serverMessage)
            }
            throw AlbusError.httpError(statusCode: http.statusCode, message: serverMessage)
        }

        return data
    }

    private func extractErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = obj["message"] as? String,
              !message.isEmpty
        else {
            return nil
        }
        return message
    }
}

// MARK: - Private Wire Payloads

private struct AnonymousSessionResponse: Decodable {
    let sessionToken: String
}

private struct IdentifyRequestBody: Encodable {
    let ssoToken: String
    let previousToken: String?
}

private struct IdentifyResponse: Decodable {
    let sessionToken: String
    let user: AlbusUser
}

private struct UnreadResponse: Decodable {
    let unreadCount: Int?
}

private struct RegisterPushDeviceBody: Encodable {
    let token: String
    let provider: String
    let appId: String
    let environment: String
    let platform: String
}

private struct UnregisterPushDeviceBody: Encodable {
    let token: String
}

private struct UnregisterPushDeviceResponse: Decodable {
    let changed: Bool
}
