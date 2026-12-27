import XCTest
@testable import Albus

final class AlbusAPITests: XCTestCase {
    func testConfigurationValidationRejectsInvalidInputs() {
        XCTAssertThrowsError(
            try AlbusAPIClient(configuration: AlbusConfiguration(
                instanceUrl: "ftp://support.acme.test",
                workspace: "acme"
            ))
        )
        XCTAssertThrowsError(
            try AlbusAPIClient(configuration: AlbusConfiguration(
                instanceUrl: "javascript:alert(1)",
                workspace: "acme"
            ))
        )
        XCTAssertThrowsError(
            try AlbusAPIClient(configuration: AlbusConfiguration(
                instanceUrl: "https://support.acme.test",
                workspace: "../evil"
            ))
        )
        XCTAssertThrowsError(
            try AlbusAPIClient(configuration: AlbusConfiguration(
                instanceUrl: "https://support.acme.test",
                workspace: ""
            ))
        )
        XCTAssertThrowsError(
            try AlbusAPIClient(configuration: AlbusConfiguration(
                instanceUrl: "https://support.acme.test",
                workspace: String(repeating: "a", count: 201)
            ))
        )
    }

    func testOriginNormalizationAndNativeHostURLGeneration() throws {
        let api = try AlbusAPIClient(configuration: AlbusConfiguration(
            instanceUrl: "HTTPS://Support.Acme.TEST:443///",
            workspace: "acme_1"
        ))
        XCTAssertEqual(api.instanceOrigin, "https://support.acme.test")
        XCTAssertEqual(api.widgetBaseUrl, "https://support.acme.test/api/quills-public/acme_1/widget")

        let url = api.nativeHostURL(options: AlbusNativeHostURLOptions(
            locale: "pt-BR",
            theme: .dark,
            product: "cloud-app",
            mode: .support,
            initial: AlbusPresentOptions(
                view: .messages,
                conversationId: "conv_123",
                articleId: "art_456",
                query: "billing"
            )
        ))

        let components = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "support.acme.test")
        XCTAssertEqual(components.path, "/api/quills-public/acme_1/widget/native")

        let items = Dictionary(
            uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") }
        )
        XCTAssertEqual(items["locale"], "pt-BR")
        XCTAssertEqual(items["theme"], "dark")
        XCTAssertEqual(items["product"], "cloud-app")
        XCTAssertEqual(items["mode"], "support")
        XCTAssertEqual(items["view"], "messages")
        XCTAssertEqual(items["conversationId"], "conv_123")
        XCTAssertEqual(items["articleId"], "art_456")
        XCTAssertEqual(items["query"], "billing")
    }

    func testCustomBaseURLAndNonDefaultPort() throws {
        let api = try AlbusAPIClient(configuration: AlbusConfiguration(
            instanceUrl: "http://localhost:3000",
            workspace: "acme",
            baseUrl: "https://proxy.acme.test:8443/custom/widget/"
        ))
        XCTAssertEqual(api.instanceOrigin, "https://proxy.acme.test:8443")
        XCTAssertEqual(api.widgetBaseUrl, "https://proxy.acme.test:8443/custom/widget")
        XCTAssertEqual(api.nativeHostURL().absoluteString, "https://proxy.acme.test:8443/custom/widget/native")
    }

    func testRetryAfterParsingNumericAndHTTPDateClamping() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        XCTAssertEqual(AlbusAPIClient.parseRetryAfter("30", now: now), 30.0)
        XCTAssertEqual(AlbusAPIClient.parseRetryAfter("0", now: now), 1.0)
        XCTAssertEqual(AlbusAPIClient.parseRetryAfter("999", now: now), 300.0)
        XCTAssertNil(AlbusAPIClient.parseRetryAfter("-5", now: now))
        XCTAssertNil(AlbusAPIClient.parseRetryAfter("not-a-date", now: now))
        XCTAssertNil(AlbusAPIClient.parseRetryAfter(nil, now: now))

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"

        let plus45s = formatter.string(from: now.addingTimeInterval(45))
        let parsed45 = AlbusAPIClient.parseRetryAfter(plus45s, now: now)
        XCTAssertEqual(parsed45 ?? -1, 45.0, accuracy: 1.0)

        let pastDate = formatter.string(from: now.addingTimeInterval(-60))
        XCTAssertEqual(AlbusAPIClient.parseRetryAfter(pastDate, now: now), 1.0)

        let farFuture = formatter.string(from: now.addingTimeInterval(3600))
        XCTAssertEqual(AlbusAPIClient.parseRetryAfter(farFuture, now: now), 300.0)
    }

    func testMintAnonymousSession429RetryAfterBackoffAndRecovery() async throws {
        let clock = TestClock()
        let server = MockAlbusServer(anonymousStatus: 429, anonymousRetryAfter: "30")
        let api = try AlbusAPIClient(
            configuration: AlbusConfiguration(
                instanceUrl: "https://support.acme.test",
                workspace: "acme",
                urlSession: server.urlSession
            ),
            now: { clock.now() }
        )

        do {
            _ = try await api.mintAnonymousSession()
            XCTFail("Expected rateLimited error")
        } catch let error as AlbusError {
            guard case .rateLimited(let retryAfter, _) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(retryAfter, 30.0)
        }

        // Second call within cooldown must NOT hit the server.
        clock.advance(by: 10)
        do {
            _ = try await api.mintAnonymousSession()
            XCTFail("Expected local backoff error")
        } catch let error as AlbusError {
            guard case .rateLimited(let retryAfter, let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(retryAfter, 20.0, accuracy: 0.1)
            XCTAssertTrue(message.lowercased().contains("rate limited"))
        }

        XCTAssertEqual(server.calls.filter { $0.url.hasSuffix("/anonymous-session") }.count, 1)

        // Advancing past cooldown allows the retry to succeed.
        clock.advance(by: 25)
        server.setAnonymousStatus(200)
        let token = try await api.mintAnonymousSession()
        XCTAssertEqual(token, "wgs_anon_1")
        XCTAssertEqual(server.calls.filter { $0.url.hasSuffix("/anonymous-session") }.count, 2)
    }

    func testFetchWorkspaceSlugExtractionAndSafety() async throws {
        let server = MockAlbusServer(workspaceSlug: "acme-canonical")
        let api = try AlbusAPIClient(configuration: AlbusConfiguration(
            instanceUrl: "https://support.acme.test",
            workspace: "ws_123",
            urlSession: server.urlSession
        ))

        let slug = await api.fetchWorkspaceSlug()
        XCTAssertEqual(slug, "acme-canonical")

        server.setWorkspaceSlug("../unsafe-slug")
        let rejected = await api.fetchWorkspaceSlug()
        XCTAssertNil(rejected)

        server.setWorkspaceSlug(nil, status: 500)
        let errored = await api.fetchWorkspaceSlug()
        XCTAssertNil(errored)
    }

    func testRejectsOversizedHTTPResponsesBeforeDecoding() async throws {
        let server = MockAlbusServer()
        let oversizedBody = Data(repeating: 0x61, count: AlbusAPIClient.maxResponseBytes + 1)
        server.setRawCustomHandler { req in
            if req.url.hasSuffix("/unread") {
                return (
                    200,
                    [
                        "Content-Type": "application/json",
                        "Content-Length": String(oversizedBody.count),
                    ],
                    oversizedBody
                )
            }
            return nil
        }

        let api = try AlbusAPIClient(configuration: AlbusConfiguration(
            instanceUrl: "https://support.acme.test",
            workspace: "acme",
            urlSession: server.urlSession
        ))

        do {
            _ = try await api.getUnreadCount(token: "wgs_test")
            XCTFail("Expected networkError for oversized response")
        } catch let error as AlbusError {
            guard case .networkError(let message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("maximum allowed size"))
        }
    }
}
