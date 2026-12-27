import XCTest
@testable import Albus

@MainActor
final class AlbusClientTests: XCTestCase {
    private let origin = "https://support.acme.test"

    func testFullSessionLifecyclePersistenceTTLEvictionIdentifyMergeAndLogout() async throws {
        let clock = TestClock()
        let server = MockAlbusServer()
        let storage = InMemorySessionStorage()

        let logRecorder = DebugLogRecorder()
        let debugLogger: @Sendable (String, [String: String]) -> Void = { msg, details in
            logRecorder.record(msg, details)
        }

        // First launch: mints and persists anonymous session when registering APNs Data token
        let client1 = AlbusClient(now: { clock.now() })
        try client1.configure(AlbusConfiguration(
            instanceUrl: origin,
            workspace: "acme",
            storage: storage,
            urlSession: server.urlSession,
            debug: true,
            debugLogger: debugLogger
        ))

        let apnsData = Data([0xde, 0xad, 0xbe, 0xef, 0x01, 0x02])
        let expectedHex = "deadbeef0102"
        let pushRes = try await client1.setPushToken(
            apnsData,
            appId: "com.acme.ios",
            environment: .sandbox
        )
        XCTAssertEqual(pushRes, AlbusPushRegistrationResult(registered: true, pushConfigured: true))
        XCTAssertEqual(server.calls.filter { $0.url.hasSuffix("/anonymous-session") }.count, 1)

        let pushCall = try XCTUnwrap(server.calls.first { $0.method == "POST" && $0.url.hasSuffix("/push-devices") })
        XCTAssertEqual(pushCall.authorization, "Bearer wgs_anon_1")
        XCTAssertEqual(pushCall.bodyDictionary?["token"] as? String, expectedHex)
        XCTAssertEqual(pushCall.bodyDictionary?["provider"] as? String, "apns")
        XCTAssertEqual(pushCall.bodyDictionary?["appId"] as? String, "com.acme.ios")
        XCTAssertEqual(pushCall.bodyDictionary?["environment"] as? String, "sandbox")
        XCTAssertEqual(pushCall.bodyDictionary?["platform"] as? String, "ios")

        // Second launch with same storage reuses persisted anonymous session without re-minting
        let client2 = AlbusClient(now: { clock.now() })
        try client2.configure(AlbusConfiguration(
            instanceUrl: origin,
            workspace: "acme",
            storage: storage,
            urlSession: server.urlSession
        ))
        let unread = await client2.getUnreadCount()
        XCTAssertEqual(unread, 2)
        XCTAssertEqual(server.calls.filter { $0.url.hasSuffix("/anonymous-session") }.count, 1)

        // Identify forwards previousToken in BOTH Authorization: Bearer header AND JSON body,
        // and re-registers the stored APNs device token under the identified Bearer token.
        let identified = await client2.identify(ssoToken: "signed-jwt-secret")
        XCTAssertTrue(identified.success)
        XCTAssertEqual(identified.user?.email, "ada@acme.test")

        let identifyCall = try XCTUnwrap(server.calls.first { $0.url.hasSuffix("/identify") })
        XCTAssertEqual(identifyCall.authorization, "Bearer wgs_anon_1")
        XCTAssertEqual(identifyCall.bodyDictionary?["ssoToken"] as? String, "signed-jwt-secret")
        XCTAssertEqual(identifyCall.bodyDictionary?["previousToken"] as? String, "wgs_anon_1")

        let pushCalls = server.calls.filter { $0.method == "POST" && $0.url.hasSuffix("/push-devices") }
        XCTAssertEqual(pushCalls.count, 2)
        XCTAssertEqual(pushCalls[1].authorization, "Bearer wgs_identified_1")
        XCTAssertEqual(pushCalls[1].bodyDictionary?["token"] as? String, expectedHex)

        // Logout unregisters push device, revokes session, clears storage, dismisses, resets unread
        client2.present(AlbusPresentOptions(view: .messages))
        var closedCount = 0
        _ = client2.on(.close) { _ in closedCount += 1 }

        await client2.logout()
        XCTAssertEqual(closedCount, 1)
        XCTAssertFalse(client2.snapshot().visible)
        XCTAssertNil(client2.snapshot().session)
        XCTAssertEqual(client2.currentUnreadCount, 0)

        let unregCall = try XCTUnwrap(server.calls.first { $0.method == "DELETE" && $0.url.hasSuffix("/push-devices") })
        XCTAssertEqual(unregCall.authorization, "Bearer wgs_identified_1")
        XCTAssertEqual(unregCall.bodyDictionary?["token"] as? String, expectedHex)
        XCTAssertTrue(server.calls.contains { $0.method == "DELETE" && $0.url.hasSuffix("/session") })

        let sessionKey = AlbusSessionStore.sessionStorageKey(origin: origin, workspace: "acme")
        XCTAssertEqual(sessionKey, "albus:ios:v1:\(origin):acme:session")
        XCTAssertNil(storage.getItem(sessionKey))

        // 8-day expired anonymous session is evicted at the real storage key and re-minted on next launch
        let store = AlbusSessionStore(storage: storage, origin: origin, workspace: "acme", now: { clock.now() })
        let eightDaysAgo = clock.now().addingTimeInterval(-8 * 24 * 60 * 60)
        store.saveSession(AlbusStoredSession(
            token: "wgs_stale_8d",
            identified: false,
            user: nil,
            savedAt: eightDaysAgo
        ))

        let client3 = AlbusClient(now: { clock.now() })
        try client3.configure(AlbusConfiguration(
            instanceUrl: origin,
            workspace: "acme",
            storage: storage,
            urlSession: server.urlSession
        ))
        _ = try await client3.setPushToken("fresh-hex-token", appId: "com.acme.ios")
        XCTAssertEqual(server.calls.filter { $0.url.hasSuffix("/anonymous-session") }.count, 2)
        XCTAssertFalse(server.calls.contains { $0.authorization == "Bearer wgs_stale_8d" })
        XCTAssertEqual(store.loadSession()?.token, "wgs_anon_2")

        // Debug logs never leak tokens or secrets
        let allLogged = logRecorder.combinedText
        XCTAssertFalse(allLogged.contains("wgs_anon_1"))
        XCTAssertFalse(allLogged.contains("wgs_identified_1"))
        XCTAssertFalse(allLogged.contains("signed-jwt-secret"))
        XCTAssertFalse(allLogged.contains(expectedHex))

        // Direct scrub verification for token/secret/key/auth keys
        let scrubbed = AlbusClient.scrubDebugDetails([
            "workspace": "acme",
            "sessionToken": "secret1",
            "widgetSecret": "secret2",
            "apiKey": "secret3",
            "authorization": "Bearer secret4",
        ])
        XCTAssertEqual(scrubbed, ["workspace": "acme"])
    }

    func testPushConfiguredFalseAnd401RecoveryForAnonymousAndIdentifiedSessions() async throws {
        let server = MockAlbusServer(pushConfigured: false)
        let storage = InMemorySessionStorage()
        let client = AlbusClient()
        try client.configure(AlbusConfiguration(
            instanceUrl: origin,
            workspace: "acme",
            storage: storage,
            urlSession: server.urlSession
        ))

        // pushConfigured: false passes through cleanly
        let reg = try await client.setPushToken("tok-1", appId: "com.acme.ios")
        XCTAssertEqual(reg, AlbusPushRegistrationResult(registered: true, pushConfigured: false))

        // Anonymous 401 on getUnreadCount clears stale session, re-mints once, and succeeds
        server.setUnreadValue(5)
        server.enqueueUnreadStatuses([401, 200])
        let count = await client.getUnreadCount()
        XCTAssertEqual(count, 5)
        XCTAssertEqual(server.calls.filter { $0.url.hasSuffix("/unread") }.count, 2)
        XCTAssertEqual(client.snapshot().session?.token, "wgs_anon_2")

        // Anonymous 401 on setPushToken re-mints once and succeeds
        server.enqueuePushStatuses([401, 200])
        let regAfter401 = try await client.setPushToken("tok-2", appId: "com.acme.ios")
        XCTAssertTrue(regAfter401.registered)
        XCTAssertEqual(client.snapshot().session?.token, "wgs_anon_3")

        // Identified 401 on setPushToken emits SESSION_EXPIRED without silent downgrade
        var receivedErrors: [(String, String)] = []
        _ = client.on(.error) { event in
            if case .error(let code, let message) = event {
                receivedErrors.append((code, message))
            }
        }

        let idRes = await client.identify(ssoToken: "valid-jwt")
        XCTAssertTrue(idRes.success)

        server.enqueuePushStatuses([401])
        do {
            _ = try await client.setPushToken("tok-id-expired", appId: "com.acme.ios")
            XCTFail("Expected AlbusError.sessionExpired")
        } catch let error as AlbusError {
            XCTAssertEqual(error, .sessionExpired)
        }
        XCTAssertTrue(receivedErrors.contains { $0.0 == "SESSION_EXPIRED" })
        XCTAssertNil(client.snapshot().session)

        // Identified 401 on getUnreadCount emits SESSION_EXPIRED without silent downgrade
        _ = await client.identify(ssoToken: "valid-jwt-2")
        receivedErrors.removeAll()
        server.enqueueUnreadStatuses([401])
        _ = await client.getUnreadCount()
        XCTAssertTrue(receivedErrors.contains { $0.0 == "SESSION_EXPIRED" })
        XCTAssertNil(client.snapshot().session)

        // Bridge SESSION_EXPIRED on anonymous session re-mints anonymous and injects into WebView
        let anonClient = AlbusClient()
        try anonClient.configure(AlbusConfiguration(
            instanceUrl: origin,
            workspace: "acme",
            storage: InMemorySessionStorage(),
            urlSession: server.urlSession
        ))
        let host = MockWebViewHost()
        let trustedURL = URL(string: "\(origin)/api/quills-public/acme/widget/native")!
        anonClient.present(AlbusPresentOptions(view: .messages))
        anonClient.attachWebView(host)
        anonClient.handleWebViewMessage(
            rawData: #"{"type":"ready","data":{}}"#,
            sourceURL: trustedURL,
            isMainFrame: true
        )
        let gotFirstSession = await host.waitUntil {
            host.scripts.contains { $0.contains("wgs_anon_4") }
        }
        XCTAssertTrue(gotFirstSession)

        anonClient.handleWebViewMessage(
            rawData: #"{"type":"identify","data":{"success":false,"error":"SESSION_EXPIRED"}}"#,
            sourceURL: trustedURL,
            isMainFrame: true
        )
        let gotRecoveredSession = await host.waitUntil {
            host.scripts.contains { $0.contains("wgs_anon_5") }
        }
        XCTAssertTrue(gotRecoveredSession)

        // Bridge SESSION_EXPIRED on identified session emits SESSION_EXPIRED and does NOT re-mint
        var bridgeErrors: [String] = []
        _ = anonClient.on(.error) { event in
            if case .error(let code, _) = event {
                bridgeErrors.append(code)
            }
        }
        _ = await anonClient.identify(ssoToken: "jwt-for-bridge")
        let countBeforeExpiry = server.calls.filter { $0.url.hasSuffix("/anonymous-session") }.count
        anonClient.handleWebViewMessage(
            rawData: #"{"type":"identify","data":{"success":false,"error":"SESSION_EXPIRED"}}"#,
            sourceURL: trustedURL,
            isMainFrame: true
        )
        let gotSessionExpired = await host.waitUntil {
            bridgeErrors.contains("SESSION_EXPIRED")
        }
        XCTAssertTrue(gotSessionExpired)
        XCTAssertNil(anonClient.snapshot().session)
        XCTAssertEqual(
            server.calls.filter { $0.url.hasSuffix("/anonymous-session") }.count,
            countBeforeExpiry
        )
    }

    func testHandlePushAwaitsCanonicalWorkspaceSlugAndManagesForegroundSuppression() async throws {
        let server = MockAlbusServer(workspaceSlug: "acme-slug")
        let client = AlbusClient()
        try client.configure(AlbusConfiguration(
            instanceUrl: origin,
            workspace: "ws_id_12345",
            storage: InMemorySessionStorage(),
            urlSession: server.urlSession
        ))

        let apnsPayload: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Acme", "body": "Hello"]],
            "quills": [
                "v": 1,
                "workspace": "ACME-SLUG",
                "conversationId": "conv_123",
                "messageId": "msg_456",
            ],
        ]
        let otherConvPayload: [AnyHashable: Any] = [
            "data": [
                "quills_v": "1",
                "workspace": "acme-slug",
                "conversation_id": "conv_789",
                "message_id": "msg_012",
            ],
        ]
        let otherWorkspacePayload: [AnyHashable: Any] = [
            "quills": [
                "v": 1,
                "workspace": "other-workspace",
                "conversationId": "conv_1",
                "messageId": "msg_1",
            ],
        ]

        XCTAssertTrue(client.isAlbusPush(apnsPayload))
        XCTAssertTrue(client.shouldShowForeground(apnsPayload))

        var openedOptions: [AlbusPresentOptions] = []
        _ = client.on(.open) { event in
            if case .open(let opts) = event {
                openedOptions.append(opts)
            }
        }

        // handlePush awaits /config.json workspaceSlug resolution, matches case-insensitively, and presents
        let handled = await client.handlePush(apnsPayload)
        XCTAssertTrue(handled)
        XCTAssertEqual(client.resolvedWorkspaceSlug, "acme-slug")
        XCTAssertEqual(openedOptions, [AlbusPresentOptions(view: .messages, conversationId: "conv_123")])

        // Same open conversation suppresses foreground banner; different conversation still shows it
        XCTAssertFalse(client.shouldShowForeground(apnsPayload))
        XCTAssertTrue(client.shouldShowForeground(otherConvPayload))

        // Different workspace is rejected
        let rejected = await client.handlePush(otherWorkspacePayload)
        XCTAssertFalse(rejected)

        // After dismiss, foreground banner shows again
        client.dismiss()
        XCTAssertTrue(client.shouldShowForeground(apnsPayload))
    }

    func testStableWebViewURLWhileMountedAndRuntimeBridgeUpdates() async throws {
        let server = MockAlbusServer()
        let client = AlbusClient()
        var openedExternalURLs: [URL] = []

        try client.configure(AlbusConfiguration(
            instanceUrl: origin,
            workspace: "acme",
            storage: InMemorySessionStorage(),
            urlSession: server.urlSession,
            onOpenExternalURL: { url in
                openedExternalURLs.append(url)
            }
        ))

        let host = MockWebViewHost()
        let trustedURL = URL(string: "\(origin)/api/quills-public/acme/widget/native")!

        client.present(AlbusPresentOptions(view: .messages, conversationId: "conv_1"))
        let initialURL = try XCTUnwrap(client.snapshot().url)

        client.attachWebView(host)
        client.handleWebViewMessage(
            rawData: #"{"type":"ready","data":{}}"#,
            sourceURL: trustedURL,
            isMainFrame: true
        )

        let synced = await host.waitUntil {
            host.scripts.contains { $0.contains("wgs_anon_1") }
        }
        XCTAssertTrue(synced)

        // Updating destination, locale, theme, and metadata while open keeps initialURL stable
        client.present(AlbusPresentOptions(view: .messages, conversationId: "conv_2"))
        client.setLocale("fr")
        client.setTheme(.dark)
        client.setMetadata(["plan": "pro", "removed": nil])

        XCTAssertEqual(client.snapshot().url, initialURL)
        XCTAssertTrue(host.scripts.contains(buildNativeCommandScript(.open(
            AlbusPresentOptions(view: .messages, conversationId: "conv_2")
        ))))
        XCTAssertTrue(host.scripts.contains(buildNativeCommandScript(.locale("fr"))))
        XCTAssertTrue(host.scripts.contains(buildNativeCommandScript(.theme(.dark))))
        XCTAssertTrue(host.scripts.contains(buildNativeCommandScript(.metadata(["plan": "pro", "removed": nil]))))

        // Bridge unread updates live subscribers; untrusted origin or subframe is ignored
        var unreadUpdates: [Int] = []
        let sub = client.onUnreadCountChange { unreadUpdates.append($0) }

        client.handleWebViewMessage(
            rawData: #"{"type":"unread","data":{"count":99}}"#,
            sourceURL: URL(string: "https://evil.test/page"),
            isMainFrame: true
        )
        client.handleWebViewMessage(
            rawData: #"{"type":"unread","data":{"count":88}}"#,
            sourceURL: trustedURL,
            isMainFrame: false
        )
        client.handleWebViewMessage(
            rawData: #"{"type":"unread","data":{"count":4}}"#,
            sourceURL: trustedURL,
            isMainFrame: true
        )
        XCTAssertEqual(unreadUpdates, [4])

        // Foreground refresh updates unread count
        server.setUnreadValue(7)
        let fgUnread = await client.handleAppForeground()
        XCTAssertEqual(fgUnread, 7)
        XCTAssertEqual(unreadUpdates, [4, 7])

        // Bridge navigate opens safe http(s) URL externally and blocks javascript:
        client.handleWebViewMessage(
            rawData: #"{"type":"navigate","data":{"url":"https://docs.acme.test/faq"}}"#,
            sourceURL: trustedURL,
            isMainFrame: true
        )
        client.handleWebViewMessage(
            rawData: #"{"type":"navigate","data":{"url":"javascript:alert(1)"}}"#,
            sourceURL: trustedURL,
            isMainFrame: true
        )
        XCTAssertEqual(openedExternalURLs, [URL(string: "https://docs.acme.test/faq")!])

        sub.cancel()
        server.setUnreadValue(11)
        _ = await client.getUnreadCount()
        XCTAssertEqual(unreadUpdates, [4, 7])
    }

    func testClosedWebViewIdentifyThenLogoutDoesNotClobberFreshAnonymousSession() async throws {
        let server = MockAlbusServer()
        let client = AlbusClient()
        try client.configure(AlbusConfiguration(
            instanceUrl: origin,
            workspace: "acme",
            storage: InMemorySessionStorage(),
            urlSession: server.urlSession
        ))

        // Mutate auth while WebView is closed
        let idResult = await client.identify(ssoToken: "signed-jwt-closed")
        XCTAssertTrue(idResult.success)
        await client.logout()

        // Now open WebView and fire ready
        let host = MockWebViewHost()
        let trustedURL = URL(string: "\(origin)/api/quills-public/acme/widget/native")!
        client.present(AlbusPresentOptions(view: .messages))
        client.attachWebView(host)
        client.handleWebViewMessage(
            rawData: #"{"type":"ready","data":{}}"#,
            sourceURL: trustedURL,
            isMainFrame: true
        )

        let expectedFreshSessionScript = buildNativeCommandScript(.session(token: "wgs_anon_1", user: nil))
        let receivedFresh = await host.waitUntil {
            host.scripts.contains(expectedFreshSessionScript)
        }
        XCTAssertTrue(receivedFresh)

        // Stale session: null and previous identified token MUST NOT be injected
        let nullSessionScript = buildNativeCommandScript(.session(token: nil))
        XCTAssertFalse(host.scripts.contains(nullSessionScript))
        XCTAssertFalse(host.scripts.contains { $0.contains("wgs_identified_1") })
    }

    func testTokenRedactionInDescriptionsAndDebugDescriptions() {
        let secretSession = AlbusStoredSession(
            token: "wgs_super_secret_token_999",
            identified: true,
            user: AlbusUser(id: "u1", name: "Ada", email: "ada@acme.test")
        )
        let secretPush = AlbusStoredPushRecord(
            token: "apns_super_secret_device_token_888",
            provider: "apns",
            appId: "com.acme.ios",
            environment: .production
        )
        let snapshot = AlbusMessengerSnapshot(
            configured: true,
            visible: true,
            presentOptions: AlbusPresentOptions(view: .messages),
            unreadCount: 3,
            url: URL(string: "\(origin)/api/quills-public/acme/widget/native"),
            instanceOrigin: origin,
            session: secretSession
        )

        for rendered in [
            String(describing: secretSession),
            String(reflecting: secretSession),
            String(describing: snapshot),
            String(reflecting: snapshot),
        ] {
            XCTAssertTrue(rendered.contains("[REDACTED]"))
            XCTAssertFalse(rendered.contains("wgs_super_secret_token_999"))
        }

        for rendered in [
            String(describing: secretPush),
            String(reflecting: secretPush),
        ] {
            XCTAssertTrue(rendered.contains("[REDACTED]"))
            XCTAssertFalse(rendered.contains("apns_super_secret_device_token_888"))
        }
    }

    func testNavigateBridgeEventUsesPerViewOverrideAndBlocksUnsafeSchemes() throws {
        let server = MockAlbusServer()
        let client = AlbusClient()
        var configURLs: [URL] = []
        var viewOverrideURLs: [URL] = []

        try client.configure(AlbusConfiguration(
            instanceUrl: origin,
            workspace: "acme",
            storage: InMemorySessionStorage(),
            urlSession: server.urlSession,
            onOpenExternalURL: { url in configURLs.append(url) }
        ))

        let trustedURL = URL(string: "\(origin)/api/quills-public/acme/widget/native")!
        client.handleWebViewMessage(
            rawData: #"{"type":"navigate","data":{"url":"https://docs.acme.test/guide"}}"#,
            sourceURL: trustedURL,
            isMainFrame: true,
            onOpenExternalURL: { url in viewOverrideURLs.append(url) }
        )
        client.handleWebViewMessage(
            rawData: #"{"type":"navigate","data":{"url":"javascript:alert(1)"}}"#,
            sourceURL: trustedURL,
            isMainFrame: true,
            onOpenExternalURL: { url in viewOverrideURLs.append(url) }
        )
        client.handleWebViewMessage(
            rawData: #"{"type":"navigate","data":{"url":"file:///etc/passwd"}}"#,
            sourceURL: trustedURL,
            isMainFrame: true,
            onOpenExternalURL: { url in viewOverrideURLs.append(url) }
        )

        XCTAssertEqual(viewOverrideURLs, [URL(string: "https://docs.acme.test/guide")!])
        XCTAssertTrue(configURLs.isEmpty)
    }

    func testHandlePushReturnsFalseWhenNotConfigured() async {
        let client = AlbusClient()
        let payload = AlbusPushPayload(workspace: "acme", conversationId: "conv_1", messageId: "msg_1")
        let handled = await client.handlePush(payload)
        XCTAssertFalse(handled)
    }

    func testLogoutRacingWithInFlightSyncSessionDoesNotPoisonKeychain() async throws {
        let server = MockAlbusServer()
        let storage = InMemorySessionStorage()
        let anonStarted = AsyncSignal()
        let releaseAnon = DispatchSemaphore(value: 0)

        server.setCustomHandler { req in
            if req.method == "POST", req.url.hasSuffix("/anonymous-session") {
                anonStarted.signal()
                _ = releaseAnon.wait(timeout: .now() + 5)
                return (200, [:], ["sessionToken": "wgs_stale_raced_anon"])
            }
            return nil
        }

        let client = AlbusClient()
        try client.configure(AlbusConfiguration(
            instanceUrl: origin,
            workspace: "acme",
            storage: storage,
            urlSession: server.urlSession
        ))

        let host = MockWebViewHost()
        let trustedURL = URL(string: "\(origin)/api/quills-public/acme/widget/native")!
        client.present(AlbusPresentOptions(view: .messages))
        client.attachWebView(host)
        client.handleWebViewMessage(
            rawData: #"{"type":"ready","data":{}}"#,
            sourceURL: trustedURL,
            isMainFrame: true
        )

        // Wait until POST /anonymous-session is actually in flight on URLSession's worker thread.
        await anonStarted.wait()

        // Trigger logout while anonymous-session mint is still in flight.
        await client.logout()
        releaseAnon.signal()

        // Allow any trailing continuation to settle.
        try? await Task.sleep(nanoseconds: 50_000_000)

        let sessionKey = AlbusSessionStore.sessionStorageKey(origin: origin, workspace: "acme")
        XCTAssertNil(storage.getItem(sessionKey))
        XCTAssertNil(client.snapshot().session)
        XCTAssertFalse(host.scripts.contains { $0.contains("wgs_stale_raced_anon") })
    }

    func testSetPushToken401DuringConcurrentIdentifyDoesNotWipeIdentifiedSession() async throws {
        let server = MockAlbusServer()
        let storage = InMemorySessionStorage()
        let client = AlbusClient()
        try client.configure(AlbusConfiguration(
            instanceUrl: origin,
            workspace: "acme",
            storage: storage,
            urlSession: server.urlSession
        ))

        // Seed an anonymous session first.
        _ = try await client.setPushToken("initial-tok", appId: "com.acme.ios")
        XCTAssertEqual(client.snapshot().session?.token, "wgs_anon_1")

        let pushStarted = AsyncSignal()
        let releaseOldAnonPush401 = DispatchSemaphore(value: 0)

        server.setCustomHandler { req in
            // Only gate the push registration carrying the old anonymous token, then return 401
            // (simulating the server revoking the anonymous token as identify() merges it).
            if req.method == "POST",
               req.url.hasSuffix("/push-devices"),
               req.authorization == "Bearer wgs_anon_1"
            {
                pushStarted.signal()
                _ = releaseOldAnonPush401.wait(timeout: .now() + 5)
                return (401, [:], ["message": "Anonymous session merged"])
            }
            return nil
        }

        var errorCodes: [String] = []
        _ = client.on(.error) { event in
            if case .error(let code, _) = event {
                errorCodes.append(code)
            }
        }

        // Launch setPushToken under wgs_anon_1.
        let pushTask = Task {
            try await client.setPushToken("raced-apns-tok", appId: "com.acme.ios")
        }

        await pushStarted.wait()

        // Concurrently identify() succeeds and stores wgs_identified_1.
        let idResult = await client.identify(ssoToken: "valid-jwt-race")
        XCTAssertTrue(idResult.success)
        XCTAssertEqual(client.snapshot().session?.token, "wgs_identified_1")

        // Release the stale 401 from the pre-identify push request.
        releaseOldAnonPush401.signal()
        let pushResult = try await pushTask.value
        XCTAssertTrue(pushResult.registered)

        // Identified session MUST remain intact in both memory and Keychain, with no SESSION_EXPIRED.
        XCTAssertEqual(client.snapshot().session?.token, "wgs_identified_1")
        XCTAssertEqual(client.snapshot().session?.identified, true)
        let store = AlbusSessionStore(storage: storage, origin: origin, workspace: "acme")
        XCTAssertEqual(store.loadSession()?.token, "wgs_identified_1")
        XCTAssertFalse(errorCodes.contains("SESSION_EXPIRED"))
    }
}
