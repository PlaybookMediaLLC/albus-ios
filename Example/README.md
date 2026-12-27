# Albus iOS Example

Minimal SwiftUI + `AppDelegate` sample demonstrating:

- `Albus.configure(_:)` during app launch (`AppDelegate.swift`)
- Server-signed `Albus.identify(ssoToken:)` (without embedding any widget secret on device)
- APNs registration (`didRegisterForRemoteNotificationsWithDeviceToken` → `Albus.setPushToken(_:appId:environment:)`)
- `UNUserNotificationCenterDelegate` foreground suppression (`Albus.shouldShowForeground(_:)`) and deep-link handling (`Albus.handlePush(_:)`)
- Live unread badge subscription (`Albus.onUnreadCountChange(_:)`) and foreground refresh (`Albus.handleAppForeground()`)
- SwiftUI sheet presentation with `AlbusMessengerView`
- Clean sign-out via `Albus.logout()`

## Running in Xcode

1. Create a new iOS App project in Xcode (iOS 15.0+ deployment target).
2. Add the local `albus-ios` package (or `https://github.com/PlaybookMediaLLC/albus-ios`) via **File → Add Package Dependencies…** and link the `Albus` product.
3. Replace your app's entry files with `AlbusExampleApp.swift` and `AppDelegate.swift`.
4. Enable the **Push Notifications** capability in **Signing & Capabilities** (requires a real iOS device for APNs tokens).
5. Set scheme environment variables `ALBUS_INSTANCE_URL`, `ALBUS_WORKSPACE`, and optionally `ALBUS_DEMO_SSO_TOKEN` (signed on your backend).
