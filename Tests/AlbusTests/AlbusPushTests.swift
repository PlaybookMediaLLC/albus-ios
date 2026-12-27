import XCTest
@testable import Albus

final class AlbusPushTests: XCTestCase {
    func testHexTokenConversionFromAPNsData() {
        let data = Data([0x00, 0x0a, 0x1b, 0xfe, 0xff, 0x42])
        XCTAssertEqual(AlbusPush.hexToken(from: data), "000a1bfeff42")
        XCTAssertEqual(AlbusPush.hexToken(from: Data()), "")
    }

    func testParseAPNsFCMAndNestedPayloads() {
        let apns: [AnyHashable: Any] = [
            "aps": ["alert": ["title": "Acme", "body": "New reply"]],
            "quills": [
                "v": 1,
                "workspace": "acme-slug",
                "conversationId": "conv_123",
                "messageId": "msg_456",
            ],
        ]
        XCTAssertTrue(AlbusPush.isAlbusPush(apns))
        XCTAssertEqual(
            AlbusPush.parse(apns),
            AlbusPushPayload(v: 1, workspace: "acme-slug", conversationId: "conv_123", messageId: "msg_456")
        )

        let fcmNested: [AnyHashable: Any] = [
            "data": [
                "quills_v": "1",
                "workspace": "acme-slug",
                "conversation_id": "conv_789",
                "message_id": "msg_012",
            ],
        ]
        XCTAssertTrue(AlbusPush.isAlbusPush(fcmNested))
        XCTAssertEqual(AlbusPush.parse(fcmNested)?.conversationId, "conv_789")

        let userInfoWrapped: [AnyHashable: Any] = [
            "userInfo": [
                "quills": [
                    "v": "1",
                    "workspace": "acme",
                    "conversationId": "conv_wrap",
                    "messageId": "msg_wrap",
                ],
            ],
        ]
        XCTAssertEqual(AlbusPush.parse(userInfoWrapped)?.conversationId, "conv_wrap")

        let deepWrapped: [AnyHashable: Any] = [
            "notification": [
                "request": [
                    "content": [
                        "data": [
                            "quills_v": "1",
                            "workspace": "acme",
                            "conversation_id": "conv_deep",
                            "message_id": "msg_deep",
                        ],
                    ],
                ],
            ],
        ]
        XCTAssertEqual(AlbusPush.parse(deepWrapped)?.conversationId, "conv_deep")
    }

    func testRejectsMalformedUnsafeOrBooleanVersionPayloads() {
        XCTAssertFalse(AlbusPush.isAlbusPush(["other": "payload"]))

        // Boolean true must NEVER pass as version 1.
        let boolVersion: [AnyHashable: Any] = [
            "quills": [
                "v": true,
                "workspace": "acme",
                "conversationId": "conv_1",
                "messageId": "msg_1",
            ],
        ]
        XCTAssertNil(AlbusPush.parse(boolVersion))

        // Unsupported version
        let versionTwo: [AnyHashable: Any] = [
            "quills": [
                "v": 2,
                "workspace": "acme",
                "conversationId": "conv_1",
                "messageId": "msg_1",
            ],
        ]
        XCTAssertNil(AlbusPush.parse(versionTwo))

        // Unsafe characters in conversationId / workspace
        let unsafeId: [AnyHashable: Any] = [
            "quills": [
                "v": 1,
                "workspace": "acme",
                "conversationId": "conv_1/../../admin",
                "messageId": "msg_1",
            ],
        ]
        XCTAssertNil(AlbusPush.parse(unsafeId))

        // Over-length ID (> 200 chars)
        let tooLong: [AnyHashable: Any] = [
            "quills": [
                "v": 1,
                "workspace": "acme",
                "conversationId": String(repeating: "c", count: 201),
                "messageId": "msg_1",
            ],
        ]
        XCTAssertNil(AlbusPush.parse(tooLong))
    }

    func testMatchesWorkspaceAndShouldShowForeground() {
        XCTAssertTrue(AlbusPush.matchesWorkspace("ACME-Slug", configured: "ws_123", resolvedSlug: "acme-slug"))
        XCTAssertTrue(AlbusPush.matchesWorkspace("ws_123", configured: "WS_123", resolvedSlug: "acme-slug"))
        XCTAssertFalse(AlbusPush.matchesWorkspace("other", configured: "ws_123", resolvedSlug: "acme-slug"))
        XCTAssertTrue(AlbusPush.matchesWorkspace("any", configured: nil, resolvedSlug: nil))

        let payload: [AnyHashable: Any] = [
            "quills": [
                "v": 1,
                "workspace": "acme-slug",
                "conversationId": "conv_1",
                "messageId": "msg_1",
            ],
        ]

        // Closed -> show banner
        XCTAssertTrue(AlbusPush.shouldShowForeground(
            payload,
            isOpen: false,
            activeConversationId: "conv_1",
            workspace: "ws_1",
            workspaceSlug: "acme-slug"
        ))

        // Open on same conversation -> suppress banner
        XCTAssertFalse(AlbusPush.shouldShowForeground(
            payload,
            isOpen: true,
            activeConversationId: "conv_1",
            workspace: "ws_1",
            workspaceSlug: "acme-slug"
        ))

        // Open on different conversation -> show banner
        XCTAssertTrue(AlbusPush.shouldShowForeground(
            payload,
            isOpen: true,
            activeConversationId: "conv_2",
            workspace: "ws_1",
            workspaceSlug: "acme-slug"
        ))

        // Open but different workspace -> show banner
        XCTAssertTrue(AlbusPush.shouldShowForeground(
            payload,
            isOpen: true,
            activeConversationId: "conv_1",
            workspace: "other-ws",
            workspaceSlug: "other-slug"
        ))

        // Non-Albus push -> always show banner
        XCTAssertTrue(AlbusPush.shouldShowForeground(
            ["aps": ["alert": "Marketing"]],
            isOpen: true,
            activeConversationId: "conv_1",
            workspace: "ws_1",
            workspaceSlug: "acme-slug"
        ))
    }
}
