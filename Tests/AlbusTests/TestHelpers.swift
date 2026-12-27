import Foundation
@testable import Albus

struct RecordedHTTPRequest: Sendable {
    let method: String
    let url: String
    let authorization: String?
    let contentType: String?
    let rawBody: String?

    var bodyDictionary: [String: Any]? {
        guard let rawBody,
              let data = rawBody.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            return nil
        }
        return obj
    }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ initial: Date = Date(timeIntervalSince1970: 1_750_000_000)) {
        self.current = initial
    }

    func now() -> Date {
        lock.withLock { current }
    }

    func advance(by seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

final class AsyncSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var signaled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            signaled = true
            let current = waiters
            waiters.removeAll()
            return current
        }
        for continuation in toResume {
            continuation.resume()
        }
    }

    func wait() async {
        await withCheckedContinuation { continuation in
            let shouldResumeImmediately: Bool = lock.withLock {
                if signaled {
                    return true
                }
                waiters.append(continuation)
                return false
            }
            if shouldResumeImmediately {
                continuation.resume()
            }
        }
    }
}

final class DebugLogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(String, [String: String])] = []

    func record(_ message: String, _ details: [String: String]) {
        lock.withLock { entries.append((message, details)) }
    }

    var combinedText: String {
        lock.withLock {
            entries.map { "\($0.0) \($0.1)" }.joined(separator: "\n")
        }
    }
}

private final class MockURLHandlerRegistry: @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest, Data?) throws -> (HTTPURLResponse, Data)
    private let lock = NSLock()
    private var handlers: [String: Handler] = [:]

    func register(id: String, handler: @escaping Handler) {
        lock.withLock { handlers[id] = handler }
    }

    func unregister(id: String) {
        _ = lock.withLock { handlers.removeValue(forKey: id) }
    }

    func handler(for id: String) -> Handler? {
        lock.withLock { handlers[id] }
    }
}

final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let registry = MockURLHandlerRegistry()
    static let sessionHeader = "X-Albus-Test-Session"

    static func register(
        id: String,
        handler: @escaping @Sendable (URLRequest, Data?) throws -> (HTTPURLResponse, Data)
    ) {
        registry.register(id: id, handler: handler)
    }

    static func unregister(id: String) {
        registry.unregister(id: id)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let sessionId = request.value(forHTTPHeaderField: Self.sessionHeader) ?? ""
        let handler = Self.registry.handler(for: sessionId)

        guard let handler else {
            client?.urlProtocol(
                self,
                didFailWithError: NSError(
                    domain: "MockURLProtocol",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "No mock handler for session \(sessionId)"]
                )
            )
            return
        }

        let capturedRequest = request
        let bodyData = Self.readBody(from: request)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            do {
                let (response, data) = try handler(capturedRequest, bodyData)
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data? {
        if let body = request.httpBody {
            return body
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }

        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }

        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read < 0 { break }
            if read == 0 { break }
            data.append(buffer, count: read)
        }
        return data.isEmpty ? nil : data
    }
}

final class MockAlbusServer: @unchecked Sendable {
    private let lock = NSLock()
    private let sessionId = UUID().uuidString

    private var _calls: [RecordedHTTPRequest] = []
    private var anonCounter = 0
    private var workspaceSlug: String? = "acme"
    private var configStatus: Int = 200
    private var configDelayNanos: UInt64 = 0
    private var pushConfigured: Bool = true
    private var unreadValue: Int = 2
    private var unreadStatuses: [Int] = []
    private var pushStatuses: [Int] = []
    private var anonymousStatus: Int = 200
    private var anonymousRetryAfter: String?
    private var identifyStatus: Int = 200
    private var customHandler: (@Sendable (RecordedHTTPRequest) -> (Int, [String: String], Any)?)?
    private var rawCustomHandler: (@Sendable (RecordedHTTPRequest) -> (Int, [String: String], Data)?)?

    let urlSession: URLSession

    init(
        workspaceSlug: String? = "acme",
        pushConfigured: Bool = true,
        anonymousStatus: Int = 200,
        anonymousRetryAfter: String? = nil
    ) {
        self.workspaceSlug = workspaceSlug
        self.pushConfigured = pushConfigured
        self.anonymousStatus = anonymousStatus
        self.anonymousRetryAfter = anonymousRetryAfter

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        config.httpAdditionalHeaders = [MockURLProtocol.sessionHeader: sessionId]
        self.urlSession = URLSession(configuration: config)

        let weakBox = WeakServerBox(self)
        MockURLProtocol.register(id: sessionId) { request, bodyData in
            guard let server = weakBox.server else {
                throw NSError(domain: "MockAlbusServer", code: -2)
            }
            return server.handle(request: request, bodyData: bodyData)
        }
    }

    deinit {
        MockURLProtocol.unregister(id: sessionId)
    }

    var calls: [RecordedHTTPRequest] {
        lock.withLock { _calls }
    }

    func setUnreadValue(_ value: Int) {
        lock.withLock { unreadValue = value }
    }

    func enqueueUnreadStatuses(_ statuses: [Int]) {
        lock.withLock { unreadStatuses = statuses }
    }

    func enqueuePushStatuses(_ statuses: [Int]) {
        lock.withLock { pushStatuses = statuses }
    }

    func setAnonymousStatus(_ status: Int, retryAfter: String? = nil) {
        lock.withLock {
            anonymousStatus = status
            anonymousRetryAfter = retryAfter
        }
    }

    func setIdentifyStatus(_ status: Int) {
        lock.withLock { identifyStatus = status }
    }

    func setWorkspaceSlug(_ slug: String?, status: Int = 200) {
        lock.withLock {
            workspaceSlug = slug
            configStatus = status
        }
    }

    func setCustomHandler(_ handler: (@Sendable (RecordedHTTPRequest) -> (Int, [String: String], Any)?)?) {
        lock.withLock { customHandler = handler }
    }

    func setRawCustomHandler(_ handler: (@Sendable (RecordedHTTPRequest) -> (Int, [String: String], Data)?)?) {
        lock.withLock { rawCustomHandler = handler }
    }

    private func handle(request: URLRequest, bodyData: Data?) -> (HTTPURLResponse, Data) {
        let urlString = request.url?.absoluteString ?? ""
        let method = request.httpMethod ?? "GET"
        let rawBody = bodyData.flatMap { String(data: $0, encoding: .utf8) }
        let recorded = RecordedHTTPRequest(
            method: method,
            url: urlString,
            authorization: request.value(forHTTPHeaderField: "Authorization"),
            contentType: request.value(forHTTPHeaderField: "Content-Type"),
            rawBody: rawBody
        )

        let (override, rawOverride): (
            (@Sendable (RecordedHTTPRequest) -> (Int, [String: String], Any)?)?,
            (@Sendable (RecordedHTTPRequest) -> (Int, [String: String], Data)?)?
        ) = lock.withLock {
            _calls.append(recorded)
            return (customHandler, rawCustomHandler)
        }

        // Invoke custom handlers OUTSIDE `lock` so concurrent requests (e.g. identify() racing
        // with a gated setPushToken() or logout() racing with anonymous-session) never deadlock!
        if let rawResult = rawOverride?(recorded) {
            let (status, headers, rawData) = rawResult
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            return (response, rawData)
        }

        if let (status, headers, payload) = override?(recorded) {
            return buildResponse(url: request.url!, status: status, headers: headers, payload: payload)
        }

        if method == "GET", urlString.hasSuffix("/config.json") {
            let (status, slug) = lock.withLock { (configStatus, workspaceSlug) }
            if status != 200 {
                return buildResponse(url: request.url!, status: status, payload: ["message": "Not found"])
            }
            if let slug {
                return buildResponse(
                    url: request.url!,
                    status: 200,
                    payload: ["enabled": true, "config": ["workspaceSlug": slug]]
                )
            }
            return buildResponse(url: request.url!, status: 200, payload: ["enabled": true])
        }

        if method == "POST", urlString.hasSuffix("/anonymous-session") {
            let (status, retryAfter, token) = lock.withLock { () -> (Int, String?, String) in
                if anonymousStatus != 200 {
                    return (anonymousStatus, anonymousRetryAfter, "")
                }
                anonCounter += 1
                return (200, nil, "wgs_anon_\(anonCounter)")
            }
            if status != 200 {
                var headers: [String: String] = [:]
                if let retryAfter { headers["Retry-After"] = retryAfter }
                return buildResponse(
                    url: request.url!,
                    status: status,
                    headers: headers,
                    payload: ["message": "Rate limited"]
                )
            }
            return buildResponse(url: request.url!, status: 200, payload: ["sessionToken": token])
        }

        if method == "POST", urlString.hasSuffix("/identify") {
            let status = lock.withLock { identifyStatus }
            if status != 200 {
                return buildResponse(
                    url: request.url!,
                    status: status,
                    payload: ["message": "Invalid ssoToken"]
                )
            }
            return buildResponse(
                url: request.url!,
                status: 200,
                payload: [
                    "sessionToken": "wgs_identified_1",
                    "user": [
                        "id": "cust_1",
                        "name": "Ada Lovelace",
                        "email": "ada@acme.test",
                        "avatarUrl": NSNull(),
                    ],
                ]
            )
        }

        if method == "DELETE", urlString.hasSuffix("/session") {
            return buildResponse(url: request.url!, status: 200, payload: ["revoked": true])
        }

        if method == "GET", urlString.hasSuffix("/unread") {
            let (status, unread) = lock.withLock { () -> (Int, Int) in
                let nextStatus = unreadStatuses.isEmpty ? 200 : unreadStatuses.removeFirst()
                return (nextStatus, unreadValue)
            }
            if status != 200 {
                return buildResponse(url: request.url!, status: status, payload: ["message": "Unauthorized"])
            }
            return buildResponse(url: request.url!, status: 200, payload: ["unreadCount": unread])
        }

        if method == "POST", urlString.hasSuffix("/push-devices") {
            let (status, configured) = lock.withLock { () -> (Int, Bool) in
                let nextStatus = pushStatuses.isEmpty ? 200 : pushStatuses.removeFirst()
                return (nextStatus, pushConfigured)
            }
            if status != 200 {
                return buildResponse(url: request.url!, status: status, payload: ["message": "Unauthorized"])
            }
            return buildResponse(
                url: request.url!,
                status: 200,
                payload: ["registered": true, "pushConfigured": configured]
            )
        }

        if method == "DELETE", urlString.hasSuffix("/push-devices") {
            return buildResponse(url: request.url!, status: 200, payload: ["changed": true])
        }

        return buildResponse(url: request.url!, status: 404, payload: ["message": "Not found"])
    }

    private func buildResponse(
        url: URL,
        status: Int,
        headers: [String: String] = [:],
        payload: Any
    ) -> (HTTPURLResponse, Data) {
        var mergedHeaders = headers
        mergedHeaders["Content-Type"] = "application/json"
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: mergedHeaders
        )!
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        return (response, data)
    }
}

private final class WeakServerBox: @unchecked Sendable {
    weak var server: MockAlbusServer?
    init(_ server: MockAlbusServer) {
        self.server = server
    }
}

@MainActor
final class MockWebViewHost: AlbusWebViewHost {
    private(set) var scripts: [String] = []
    private var waiters: [() -> Void] = []

    func evaluateAlbusJavaScript(_ script: String) {
        scripts.append(script)
        let current = waiters
        waiters.removeAll()
        for waiter in current {
            waiter()
        }
    }

    func waitUntil(
        timeoutSeconds: TimeInterval = 2.0,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while !condition() {
            if Date() >= deadline { return false }
            await Task.yield()
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return true
    }
}
