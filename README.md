# Albus iOS SDK

Official Swift Package Manager SDK for embedding the Albus in-app support messenger, help center, feedback board, changelog, and native APNs push notifications in iOS apps.

- **Platforms**: iOS 15.0+ (macOS 13.0+ for core SDK & SwiftPM testing)
- **Swift**: Swift 5.9+ (strict concurrency safe, `@MainActor` & `Sendable`)
- **Zero third-party dependencies**: Built exclusively on `Foundation`, `Security`, `WebKit`, `UIKit`, and `SwiftUI`

## Installation (Swift Package Manager)

### Xcode

1. Open **File → Add Package Dependencies…**
2. Enter the repository URL:
   ```text
   https://github.com/PlaybookMediaLLC/albus-ios
   ```
3. Add the **`Albus`** library product to your app target.

### `Package.swift`

```swift
dependencies: [
    .package(url: "https://github.com/PlaybookMediaLLC/albus-ios.git", from: "0.1.0"),
],
targets: [
    .target(
        name: "MyApp",
        dependencies: [
            .product(name: "Albus", package: "albus-ios"),
        ]
    ),
]
```

## Quick Start

### 1. Configure at App Launch

Call `Albus.configure(_:)` once early in your app lifecycle (for example in `AppDelegate.application(_:didFinishLaunchingWithOptions:)` or your SwiftUI `App.init()`):

```swift
import Albus

try Albus.configure(
    AlbusConfiguration(
        instanceUrl: "https://support.acme.com",
        workspace: "acme",
        locale: "en",
        theme: .auto,
        debug: false
    )
)
```

Sessions are persisted securely in the iOS Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) scoped per `(instanceOrigin, workspace)`, with automatic 7-day TTL eviction for anonymous sessions.

### 2. Identify Customers Safely (Server-Signed `ssoToken`)

> **Security Warning**: **NEVER** embed your workspace widget secret or sign `ssoToken` JWTs inside your iOS app binary. Always mint short-lived HS256 `ssoToken` JWTs on your backend server and fetch them for the authenticated user.

```swift
let ssoToken = try await myBackend.fetchAlbusSSOToken()
let result = await Albus.identify(ssoToken: ssoToken)
if result.success, let user = result.user {
    print("Identified customer: \(user.email)")
}
```

If the user previously started an anonymous conversation, `Albus.identify(ssoToken:)` automatically forwards the stored anonymous session token as both `Authorization: Bearer <previousToken>` and `previousToken` in the request body so conversations merge into the verified customer profile, and re-registers any stored APNs device token under the identified session.

### 3. Present the Messenger

#### SwiftUI (`AlbusMessengerView`)

```swift
import Albus
import SwiftUI

struct SupportScreen: View {
    @State private var showMessenger = false
    @State private var unreadCount = 0

    var body: some View {
        Button("Support (\(unreadCount))") {
            showMessenger = true
        }
        .sheet(isPresented: $showMessenger) {
            AlbusMessengerView(
                options: AlbusPresentOptions(view: .messages),
                onDismiss: { showMessenger = false }
            )
            .ignoresSafeArea()
        }
        .task {
            _ = Albus.onUnreadCountChange { unreadCount = $0 }
            unreadCount = await Albus.getUnreadCount()
        }
    }
}
```

#### UIKit (`Albus.present(_:from:)`)

```swift
import Albus
import UIKit

final class SettingsViewController: UIViewController {
    @objc func didTapHelp() {
        Albus.present(
            AlbusPresentOptions(view: .messages),
            from: self
        )
    }
}
```

You can also deep-link straight to a conversation, help article, or feedback view:

```swift
Albus.present(AlbusPresentOptions(view: .messages, conversationId: "conv_01h..."), from: self)
Albus.present(AlbusPresentOptions(view: .help, articleId: "art_01h..."), from: self)
```

### 4. APNs Push Notifications & Deep Linking

Wire `AppDelegate` and `UNUserNotificationCenterDelegate` to register the raw APNs `deviceToken: Data`, suppress redundant foreground banners when the user is already viewing the conversation, and open tapped notifications directly in the messenger:

```swift
import Albus
import UIKit
import UserNotifications

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        try? Albus.configure(
            AlbusConfiguration(
                instanceUrl: "https://support.acme.com",
                workspace: "acme"
            )
        )
        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let appId = Bundle.main.bundleIdentifier ?? "com.acme.ios"
        #if DEBUG
        let environment: AlbusPushEnvironment = .sandbox
        #else
        let environment: AlbusPushEnvironment = .production
        #endif

        Task {
            _ = try? await Albus.setPushToken(
                deviceToken,
                appId: appId,
                environment: environment
            )
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        guard let payload = AlbusPush.parse(notification.request.content.userInfo) else {
            return [.banner, .sound, .badge]
        }
        let show = await MainActor.run { Albus.shouldShowForeground(payload) }
        return show ? [.banner, .sound, .badge] : []
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        if let payload = AlbusPush.parse(response.notification.request.content.userInfo) {
            _ = await Albus.handlePush(payload)
        }
    }
}
```

### 5. Unread Count & Foreground Refresh

```swift
let subscription = Albus.onUnreadCountChange { count in
    // Update badge UI
}

// Refresh on demand or when the app becomes active
let count = await Albus.handleAppForeground()

// Cancel when no longer needed
subscription.cancel()
```

### 6. Logout

Call `Albus.logout()` when your user signs out. This unregisters the APNs device token, revokes the active widget session on the server, clears Keychain session storage, dismisses the messenger if open, and resets the unread count to `0`:

```swift
await Albus.logout()
```

### 7. Runtime Preferences & Debug Logging

```swift
Albus.setLocale("fr")
Albus.setTheme(.dark)
Albus.setMetadata(["plan": "pro", "legacyFlag": nil]) // pass nil to clear a key
```

Enable PII-free diagnostics by passing `debug: true` in `AlbusConfiguration`. Keys containing `token`, `secret`, `key`, or `auth` are always stripped before logging.

## Security & WebView Hardening

- **Origin-locked WebView**: `WKNavigationDelegate` permits only `about:blank` and your configured `instanceUrl` origin inside the WebView. External `http(s)` links and popup targets open in Safari (or your `onOpenExternalURL` callback), while `file:`, `javascript:`, and `data:` schemes are strictly blocked.
- **Fail-closed bridge**: Inbound `window.webkit.messageHandlers.quills` messages require `isMainFrame == true`, a valid `securityOrigin` and `request.url` matching your exact `instanceOrigin`, and an allowlisted event type.
- **Injection-safe commands**: Outbound commands sent to `window.QuillsNative.receive(...)` use double JSON serialization and safe Unicode escaping so arbitrary strings can never break out into executable JavaScript.
- **Keychain persistence**: Tokens are stored in Keychain (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`) and never passed in WebView URLs or debug logs.

## Example App

See [`Example/`](./Example) for a complete SwiftUI + `AppDelegate` sample integrating `Albus.configure`, server-signed `identify`, APNs registration, `UNUserNotificationCenterDelegate`, unread badge updates, and `AlbusMessengerView`.

## License

MIT — Copyright (c) 2026 PlaybookMedia LLC. See [LICENSE](./LICENSE).
