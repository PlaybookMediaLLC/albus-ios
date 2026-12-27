import JavaScriptCore
import XCTest
@testable import Albus

final class AlbusBridgeTests: XCTestCase {
    private let origin = "https://support.acme.test"

    func testNavigationClassification() {
        XCTAssertEqual(
            classifyWebViewNavigation(
                urlString: "\(origin)/api/quills-public/acme/widget/native?view=messages",
                instanceOrigin: origin
            ),
            .allow
        )
        XCTAssertEqual(
            classifyWebViewNavigation(
                urlString: "https://support.acme.test:443/widget",
                instanceOrigin: origin
            ),
            .allow
        )
        XCTAssertEqual(
            classifyWebViewNavigation(urlString: "about:blank", instanceOrigin: origin),
            .allow
        )
        XCTAssertEqual(
            classifyWebViewNavigation(urlString: "https://docs.acme.test/guide", instanceOrigin: origin),
            .external
        )
        XCTAssertEqual(
            classifyWebViewNavigation(urlString: "http://support.acme.test/downgrade", instanceOrigin: origin),
            .external
        )
        XCTAssertEqual(
            classifyWebViewNavigation(urlString: "https://support.acme.test:8443/other", instanceOrigin: origin),
            .external
        )
        XCTAssertEqual(
            classifyWebViewNavigation(urlString: "file:///etc/passwd", instanceOrigin: origin),
            .block
        )
        XCTAssertEqual(
            classifyWebViewNavigation(urlString: "javascript:alert(1)", instanceOrigin: origin),
            .block
        )
        XCTAssertEqual(
            classifyWebViewNavigation(urlString: "data:text/html,<h1>xss</h1>", instanceOrigin: origin),
            .block
        )
        XCTAssertEqual(
            classifyWebViewNavigation(url: nil, instanceOrigin: origin),
            .block
        )
    }

    func testFailClosedBridgeOriginAndMainFrameValidation() {
        let readyJSON = #"{"type":"ready","data":{}}"#
        let validURL = URL(string: "\(origin)/api/quills-public/acme/widget/native")!
        let evilURL = URL(string: "https://evil.test/page")!

        // Rejects subframes (isMainFrame == false)
        XCTAssertNil(parseWebViewBridgeMessage(
            rawData: readyJSON,
            sourceURL: validURL,
            isMainFrame: false,
            instanceOrigin: origin
        ))

        // Rejects missing / nil / empty source URL
        XCTAssertNil(parseWebViewBridgeMessage(
            rawData: readyJSON,
            sourceURL: nil,
            isMainFrame: true,
            instanceOrigin: origin
        ))
        XCTAssertNil(parseWebViewBridgeMessage(
            rawData: readyJSON,
            sourceURLString: "",
            isMainFrame: true,
            instanceOrigin: origin
        ))

        // Rejects untrusted origin
        XCTAssertNil(parseWebViewBridgeMessage(
            rawData: readyJSON,
            sourceURL: evilURL,
            isMainFrame: true,
            instanceOrigin: origin
        ))

        // Rejects malformed JSON and non-allowlisted event types
        XCTAssertNil(parseWebViewBridgeMessage(
            rawData: "{not-json",
            sourceURL: validURL,
            isMainFrame: true,
            instanceOrigin: origin
        ))
        XCTAssertNil(parseWebViewBridgeMessage(
            rawData: #"{"type":"exec","data":{}}"#,
            sourceURL: validURL,
            isMainFrame: true,
            instanceOrigin: origin
        ))

        // Rejects boolean count in unread
        XCTAssertNil(parseWebViewBridgeMessage(
            rawData: #"{"type":"unread","data":{"count":true}}"#,
            sourceURL: validURL,
            isMainFrame: true,
            instanceOrigin: origin
        ))

        // Accepts unread counts 0 and 1 (regression test for Darwin NSNumber-to-Bool bridging!)
        XCTAssertEqual(
            parseWebViewBridgeMessage(rawData: #"{"type":"unread","data":{"count":0}}"#, sourceURL: validURL, isMainFrame: true, instanceOrigin: origin),
            .unread(count: 0)
        )
        XCTAssertEqual(
            parseWebViewBridgeMessage(rawData: #"{"type":"unread","data":{"count":1}}"#, sourceURL: validURL, isMainFrame: true, instanceOrigin: origin),
            .unread(count: 1)
        )
        // Rejects boolean false and fractional floats in unread
        XCTAssertNil(parseWebViewBridgeMessage(
            rawData: #"{"type":"unread","data":{"count":false}}"#,
            sourceURL: validURL,
            isMainFrame: true,
            instanceOrigin: origin
        ))
        XCTAssertNil(parseWebViewBridgeMessage(
            rawData: #"{"type":"unread","data":{"count":1.5}}"#,
            sourceURL: validURL,
            isMainFrame: true,
            instanceOrigin: origin
        ))
        // Rejects numeric 1 masquerading as boolean `success` in identify
        XCTAssertNil(parseWebViewBridgeMessage(
            rawData: #"{"type":"identify","data":{"success":1}}"#,
            sourceURL: validURL,
            isMainFrame: true,
            instanceOrigin: origin
        ))

        // Accepts all 7 allowlisted event types from trusted main frame
        XCTAssertEqual(
            parseWebViewBridgeMessage(rawData: readyJSON, sourceURL: validURL, isMainFrame: true, instanceOrigin: origin),
            .ready
        )
        XCTAssertEqual(
            parseWebViewBridgeMessage(
                rawData: #"{"type":"open","data":{"view":"messages","conversationId":"conv_9"}}"#,
                sourceURL: validURL,
                isMainFrame: true,
                instanceOrigin: origin
            ),
            .open(AlbusPresentOptions(view: .messages, conversationId: "conv_9"))
        )
        XCTAssertEqual(
            parseWebViewBridgeMessage(rawData: #"{"type":"close","data":{}}"#, sourceURL: validURL, isMainFrame: true, instanceOrigin: origin),
            .close
        )
        XCTAssertEqual(
            parseWebViewBridgeMessage(rawData: #"{"type":"unread","data":{"count":4}}"#, sourceURL: validURL, isMainFrame: true, instanceOrigin: origin),
            .unread(count: 4)
        )
        XCTAssertEqual(
            parseWebViewBridgeMessage(
                rawData: #"{"type":"identify","data":{"success":false,"error":"SESSION_EXPIRED"}}"#,
                sourceURL: validURL,
                isMainFrame: true,
                instanceOrigin: origin
            ),
            .identify(success: false, user: nil, anonymous: false, error: "SESSION_EXPIRED")
        )
        XCTAssertEqual(
            parseWebViewBridgeMessage(
                rawData: #"{"type":"error","data":{"code":"RATE_LIMITED","message":"Slow down"}}"#,
                sourceURL: validURL,
                isMainFrame: true,
                instanceOrigin: origin
            ),
            .error(code: "RATE_LIMITED", message: "Slow down")
        )
        XCTAssertEqual(
            parseWebViewBridgeMessage(
                rawData: #"{"type":"navigate","data":{"url":"https://docs.acme.test/help"}}"#,
                sourceURL: validURL,
                isMainFrame: true,
                instanceOrigin: origin
            ),
            .navigate(url: "https://docs.acme.test/help")
        )
    }

    func testResolveVerifiedBridgeSourceURLCrossChecksSecurityOriginAndRequestURL() {
        let secValid = AlbusOrigin.url(fromSecurityOriginProtocol: "https", host: "support.acme.test", port: 0)
        let secEvil = AlbusOrigin.url(fromSecurityOriginProtocol: "https", host: "evil.test", port: 0)
        let reqValid = URL(string: "\(origin)/api/quills-public/acme/widget/native")
        let reqEvil = URL(string: "https://evil.test/page")

        XCTAssertEqual(
            resolveVerifiedBridgeSourceURL(securityOriginURL: secValid, requestURL: reqValid, instanceOrigin: origin),
            reqValid
        )
        // Fail closed when requestURL is nil even if securityOrigin matches
        XCTAssertNil(
            resolveVerifiedBridgeSourceURL(securityOriginURL: secValid, requestURL: nil, instanceOrigin: origin)
        )
        XCTAssertNil(
            resolveVerifiedBridgeSourceURL(securityOriginURL: secEvil, requestURL: reqValid, instanceOrigin: origin)
        )
        XCTAssertNil(
            resolveVerifiedBridgeSourceURL(securityOriginURL: secValid, requestURL: reqEvil, instanceOrigin: origin)
        )
        XCTAssertNil(
            resolveVerifiedBridgeSourceURL(securityOriginURL: nil, requestURL: reqValid, instanceOrigin: origin)
        )
    }

    func testDoubleJSONCommandScriptEscapesHostileStringsSafelyInRealJSContext() throws {
        let hostileValue = "\"); pwned = true; </script><script>pwned=true</script>\\n'\"\n\r\u{2028}\u{2029}//"
        let command = AlbusNativeCommand.metadata([
            "note": hostileValue,
            "cleared": nil,
        ])

        let script = buildNativeCommandScript(command)
        XCTAssertTrue(script.hasPrefix("window.QuillsNative&&window.QuillsNative.receive("))
        XCTAssertTrue(script.hasSuffix(");true;"))
        XCTAssertFalse(script.contains("</script>"))

        // Execute in real JavaScriptCore to verify no breakout and exact round-trip JSON parsing.
        let jsContext = try XCTUnwrap(JSContext())
        jsContext.evaluateScript("""
            var pwned = false;
            var received = null;
            var window = {
                QuillsNative: {
                    receive: function(raw) {
                        received = raw;
                        return true;
                    }
                }
            };
        """)

        let result = jsContext.evaluateScript(script)
        XCTAssertEqual(result?.toBool(), true)
        XCTAssertEqual(jsContext.objectForKeyedSubscript("pwned")?.toBool(), false)
        XCTAssertNil(jsContext.exception)

        let receivedRaw = try XCTUnwrap(jsContext.objectForKeyedSubscript("received")?.toString())
        let parsedData = try XCTUnwrap(receivedRaw.data(using: .utf8))
        let parsedObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: parsedData) as? [String: Any])
        XCTAssertEqual(parsedObj["type"] as? String, "metadata")
        let metadata = try XCTUnwrap(parsedObj["metadata"] as? [String: Any])
        XCTAssertEqual(metadata["note"] as? String, hostileValue)
        XCTAssertTrue(metadata["cleared"] is NSNull)
    }

    @MainActor
    func testWebViewCommandQueueLifecycle() {
        let queue = WebViewCommandQueue()
        let host = MockWebViewHost()

        // Commands sent via sendIfReady before attach/ready are dropped
        queue.sendIfReady(.session(token: nil))
        XCTAssertTrue(host.scripts.isEmpty)

        // Commands sent via send before ready are buffered until flush
        queue.attach(host)
        queue.send(.locale("fr"))
        XCTAssertTrue(host.scripts.isEmpty)

        queue.markReady()
        queue.flush()
        XCTAssertEqual(host.scripts, [buildNativeCommandScript(.locale("fr"))])

        // Once ready, sendIfReady dispatches immediately
        queue.sendIfReady(.theme(.dark))
        XCTAssertEqual(host.scripts.count, 2)
        XCTAssertEqual(host.scripts.last, buildNativeCommandScript(.theme(.dark)))

        // Detaching resets readiness and clears pending commands
        queue.detach(host)
        XCTAssertFalse(queue.isReady)
        queue.sendIfReady(.close)
        XCTAssertEqual(host.scripts.count, 2)

        // Calling markReady() or send() while detached must NOT mark ready or buffer stale commands
        queue.markReady()
        XCTAssertFalse(queue.isReady)
        queue.send(.session(token: "stale_token"))
        queue.attach(host)
        queue.markReady()
        queue.flush()
        XCTAssertEqual(host.scripts.count, 2)
    }

    func testOpenCommandOmitsEmptyStringOptionalFields() {
        let json = AlbusNativeCommand.open(
            AlbusPresentOptions(
                view: .messages,
                conversationId: "",
                articleId: "",
                postId: "",
                entryId: "",
                query: ""
            )
        ).toJSONString()
        XCTAssertEqual(json, #"{"type":"open","view":"messages"}"#)
    }
}
