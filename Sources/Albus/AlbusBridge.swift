import CoreFoundation
import Foundation

/// Outbound native-to-WebView commands accepted by `window.QuillsNative.receive(...)`.
public enum AlbusNativeCommand: Sendable, Equatable {
    case session(token: String?, user: AlbusUser? = nil)
    case open(AlbusPresentOptions)
    case close
    case locale(String)
    case theme(AlbusTheme)
    case metadata([String: String?])

    /// Encodes the command into compact JSON matching `packages/widget/src/native/host.ts`.
    public func toJSONString() -> String {
        var object: [String: Any] = [:]

        switch self {
        case .session(let token, let user):
            object["type"] = "session"
            if let token {
                object["token"] = token
                if let user {
                    var userObj: [String: Any] = [
                        "id": user.id,
                        "name": user.name,
                        "email": user.email,
                    ]
                    if let avatarUrl = user.avatarUrl {
                        userObj["avatarUrl"] = avatarUrl
                    } else {
                        userObj["avatarUrl"] = NSNull()
                    }
                    object["user"] = userObj
                }
            } else {
                object["token"] = NSNull()
            }

        case .open(let options):
            object["type"] = "open"
            if let view = options.view { object["view"] = view.rawValue }
            if let conversationId = options.conversationId, !conversationId.isEmpty {
                object["conversationId"] = conversationId
            }
            if let articleId = options.articleId, !articleId.isEmpty {
                object["articleId"] = articleId
            }
            if let postId = options.postId, !postId.isEmpty {
                object["postId"] = postId
            }
            if let entryId = options.entryId, !entryId.isEmpty {
                object["entryId"] = entryId
            }
            if let query = options.query, !query.isEmpty {
                object["query"] = query
            }

        case .close:
            object["type"] = "close"

        case .locale(let locale):
            object["type"] = "locale"
            object["locale"] = locale

        case .theme(let theme):
            object["type"] = "theme"
            object["theme"] = theme.rawValue

        case .metadata(let metadata):
            object["type"] = "metadata"
            var mapped: [String: Any] = [:]
            mapped.reserveCapacity(metadata.count)
            for (key, value) in metadata {
                mapped[key] = value ?? NSNull()
            }
            object["metadata"] = mapped
        }

        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: options),
              let json = String(data: data, encoding: .utf8)
        else {
            return "{\"type\":\"close\"}"
        }
        return json
    }
}

/// Encodes a string as a JavaScript/JSON string literal safely escaping quotes, backslashes,
/// control characters, line/paragraph separators, and `<` (preventing `</script>` breakouts).
private func jsonStringLiteral(_ value: String) -> String {
    var result = "\""
    result.reserveCapacity(value.count + 8)
    for scalar in value.unicodeScalars {
        switch scalar.value {
        case 0x22: // "
            result.append("\\\"")
        case 0x5C: // \
            result.append("\\\\")
        case 0x08:
            result.append("\\b")
        case 0x0C:
            result.append("\\f")
        case 0x0A:
            result.append("\\n")
        case 0x0D:
            result.append("\\r")
        case 0x09:
            result.append("\\t")
        case 0x3C: // <
            result.append("\\u003c")
        case 0x2028:
            result.append("\\u2028")
        case 0x2029:
            result.append("\\u2029")
        case 0x00..<0x20:
            result.append(String(format: "\\u%04x", scalar.value))
        default:
            result.unicodeScalars.append(scalar)
        }
    }
    result.append("\"")
    return result
}

/// Generates an injection script calling `window.QuillsNative.receive(...)` using double JSON
/// serialization so arbitrary strings can never break out into executable JavaScript.
public func buildNativeCommandScript(_ command: AlbusNativeCommand) -> String {
    let innerJSON = command.toJSONString()
    let encodedLiteral = jsonStringLiteral(innerJSON)
    return "window.QuillsNative&&window.QuillsNative.receive(\(encodedLiteral));true;"
}

/// Hardened navigation verdict for `WKNavigationDelegate`.
public enum AlbusNavigationDecision: Sendable, Equatable {
    case allow
    case external
    case block
}

/// Hardened WebView navigation gate: only `about:blank` and the configured `instanceOrigin` are
/// allowed inside the WebView. Other `http`/`https` URLs must open externally; all other schemes
/// (`file:`, `javascript:`, `data:`, etc.) are strictly blocked.
public func classifyWebViewNavigation(
    url: URL?,
    instanceOrigin: String
) -> AlbusNavigationDecision {
    guard let url else { return .block }
    return classifyWebViewNavigation(urlString: url.absoluteString, instanceOrigin: instanceOrigin)
}

/// String overload of `classifyWebViewNavigation(url:instanceOrigin:)`.
public func classifyWebViewNavigation(
    urlString: String,
    instanceOrigin: String
) -> AlbusNavigationDecision {
    if urlString == "about:blank" {
        return .allow
    }
    guard let parsed = URL(string: urlString),
          let origin = AlbusOrigin.canonicalOrigin(for: parsed)
    else {
        return .block
    }
    return origin == instanceOrigin.lowercased() ? .allow : .external
}

/// Allowlisted inbound WebView bridge event names.
public enum AlbusBridgeEventType: String, Sendable, CaseIterable, Equatable {
    case ready
    case open
    case close
    case unread
    case identify
    case error
    case navigate
}

/// Parsed, validated inbound WebView bridge event.
public enum AlbusParsedBridgeEvent: Sendable, Equatable {
    case ready
    case open(AlbusPresentOptions)
    case close
    case unread(count: Int)
    case identify(success: Bool, user: AlbusUser?, anonymous: Bool, error: String?)
    case error(code: String, message: String)
    case navigate(url: String)
}

/// Fail-closed verification combining `WKFrameInfo.securityOrigin` and `WKFrameInfo.request.url`.
///
/// Requires BOTH a valid `securityOriginURL` AND a non-nil `requestURL` matching `instanceOrigin`.
public func resolveVerifiedBridgeSourceURL(
    securityOriginURL: URL?,
    requestURL: URL?,
    instanceOrigin: String?
) -> URL? {
    guard let instanceOrigin = instanceOrigin?.lowercased(), !instanceOrigin.isEmpty else {
        return nil
    }
    guard let securityOriginURL,
          let secOrigin = AlbusOrigin.canonicalOrigin(for: securityOriginURL),
          secOrigin == instanceOrigin
    else {
        return nil
    }
    guard let requestURL,
          let reqOrigin = AlbusOrigin.canonicalOrigin(for: requestURL),
          reqOrigin == instanceOrigin
    else {
        return nil
    }
    return requestURL
}

/// Fail-closed parser for inbound `window.webkit.messageHandlers.quills.postMessage` events.
///
/// Rejects any message when:
/// - `isMainFrame` is `false`
/// - `sourceURL` is `nil`, malformed, or its origin does not exactly match `instanceOrigin`
/// - `rawData` is malformed JSON or uses an event type outside the allowlist
public func parseWebViewBridgeMessage(
    rawData: String,
    sourceURL: URL?,
    isMainFrame: Bool,
    instanceOrigin: String
) -> AlbusParsedBridgeEvent? {
    guard isMainFrame else { return nil }
    guard let sourceURL,
          let sourceOrigin = AlbusOrigin.canonicalOrigin(for: sourceURL),
          sourceOrigin == instanceOrigin.lowercased()
    else {
        return nil
    }

    guard let jsonData = rawData.data(using: .utf8),
          let parsed = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
          let typeString = parsed["type"] as? String,
          let eventType = AlbusBridgeEventType(rawValue: typeString)
    else {
        return nil
    }

    let data = parsed["data"] as? [String: Any] ?? [:]

    switch eventType {
    case .ready:
        return .ready

    case .open:
        let view = (data["view"] as? String).flatMap(AlbusView.init(rawValue:))
        let options = AlbusPresentOptions(
            view: view,
            conversationId: data["conversationId"] as? String,
            articleId: data["articleId"] as? String,
            postId: data["postId"] as? String,
            entryId: data["entryId"] as? String,
            query: data["query"] as? String
        )
        return .open(options)

    case .close:
        return .close

    case .unread:
        guard let count = extractInteger(data["count"]) else { return nil }
        return .unread(count: count)

    case .identify:
        let errorMessage = data["error"] as? String
        let successValue = extractBool(data["success"])
        if errorMessage == nil && successValue == nil {
            return nil
        }
        let user = parseBridgeUser(data["user"])
        let anonymous = extractBool(data["anonymous"]) ?? false
        return .identify(
            success: successValue ?? false,
            user: user,
            anonymous: anonymous,
            error: errorMessage
        )

    case .error:
        let code = (data["code"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "WIDGET_ERROR"
        let message = (data["message"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "Widget error"
        return .error(code: code, message: message)

    case .navigate:
        guard let url = data["url"] as? String, !url.isEmpty else { return nil }
        return .navigate(url: url)
    }
}

/// String URL convenience overload for `parseWebViewBridgeMessage`.
public func parseWebViewBridgeMessage(
    rawData: String,
    sourceURLString: String?,
    isMainFrame: Bool,
    instanceOrigin: String
) -> AlbusParsedBridgeEvent? {
    let url = sourceURLString.flatMap { $0.isEmpty ? nil : URL(string: $0) }
    return parseWebViewBridgeMessage(
        rawData: rawData,
        sourceURL: url,
        isMainFrame: isMainFrame,
        instanceOrigin: instanceOrigin
    )
}

private func extractInteger(_ value: Any?) -> Int? {
    guard let value else { return nil }
    // Check exact Swift Bool type rather than `value is Bool` because on Darwin Foundation
    // `NSNumber(value: 0)` and `NSNumber(value: 1)` evaluate `is Bool == true`.
    if type(of: value) == Bool.self { return nil }
    if let number = value as? NSNumber {
        if CFGetTypeID(number) == CFBooleanGetTypeID() {
            return nil
        }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite,
              doubleValue.rounded(.towardZero) == doubleValue,
              let exact = Int(exactly: doubleValue)
        else {
            return nil
        }
        return exact
    }
    return value as? Int
}

private func extractBool(_ value: Any?) -> Bool? {
    guard let value else { return nil }
    if type(of: value) == Bool.self, let boolVal = value as? Bool {
        return boolVal
    }
    if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
        return number.boolValue
    }
    return nil
}

private func parseBridgeUser(_ value: Any?) -> AlbusUser? {
    guard let dict = value as? [String: Any],
          let id = dict["id"] as? String, !id.isEmpty,
          let name = dict["name"] as? String
    else {
        return nil
    }
    let email = (dict["email"] as? String) ?? ""
    let avatarUrl = dict["avatarUrl"] as? String
    return AlbusUser(id: id, name: name, email: email, avatarUrl: avatarUrl)
}

/// Abstraction over `WKWebView` JavaScript evaluation for testing and decoupling.
@MainActor
public protocol AlbusWebViewHost: AnyObject {
    func evaluateAlbusJavaScript(_ script: String)
}

/// Buffers outbound native WebView commands until the mounted WebView emits `ready`, and prevents
/// stale commands from closed sessions from clobbering newly minted sessions.
@MainActor
public final class WebViewCommandQueue {
    private weak var webView: (any AlbusWebViewHost)?
    private var ready: Bool = false
    private var pending: [AlbusNativeCommand] = []

    public var isReady: Bool {
        webView != nil && ready
    }

    public init() {}

    public func isAttached(_ host: any AlbusWebViewHost) -> Bool {
        webView === host
    }

    public func attach(_ handle: (any AlbusWebViewHost)?) {
        let isSameHandle = (handle != nil && webView === handle)
        self.webView = handle
        if handle == nil || !isSameHandle {
            self.ready = false
            self.pending.removeAll()
        }
    }

    public func detach(_ handle: any AlbusWebViewHost) {
        guard webView === handle else { return }
        attach(nil)
    }

    public func markReady() {
        guard webView != nil else {
            ready = false
            return
        }
        ready = true
    }

    public func clearPending() {
        pending.removeAll()
    }

    public func reset() {
        ready = false
        pending.removeAll()
    }

    public func sendIfReady(_ command: AlbusNativeCommand) {
        guard let webView, ready else { return }
        webView.evaluateAlbusJavaScript(buildNativeCommandScript(command))
    }

    public func send(_ command: AlbusNativeCommand) {
        guard let webView else { return }
        if ready {
            webView.evaluateAlbusJavaScript(buildNativeCommandScript(command))
            return
        }
        pending.append(command)
    }

    public func flush() {
        guard let webView, ready else { return }
        let queued = pending
        pending.removeAll()
        for command in queued {
            webView.evaluateAlbusJavaScript(buildNativeCommandScript(command))
        }
    }
}
