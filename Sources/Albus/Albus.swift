import Foundation

/// Public singleton facade for the Albus iOS SDK.
@MainActor
public enum Albus {
    /// Shared singleton client instance.
    public static let shared = AlbusClient()

    /// Configures the shared Albus SDK instance.
    public static func configure(_ configuration: AlbusConfiguration) throws {
        try shared.configure(configuration)
    }

    /// Identifies the customer using a backend-signed `ssoToken` JWT.
    ///
    /// Never embed or sign with your workspace widget secret inside the iOS app.
    @discardableResult
    public static func identify(ssoToken: String) async -> AlbusIdentifyResult {
        await shared.identify(ssoToken: ssoToken)
    }

    /// Unregisters push notifications, revokes the active session, clears Keychain storage,
    /// dismisses the messenger if open, and resets unread count to `0`.
    public static func logout() async {
        await shared.logout()
    }

    /// Marks the messenger visible and opens the requested destination.
    public static func present(_ options: AlbusPresentOptions = AlbusPresentOptions()) {
        shared.present(options)
    }

    /// Dismisses the messenger if currently open.
    public static func dismiss() {
        shared.dismiss()
    }

    /// Fetches and returns the current unread message count.
    @discardableResult
    public static func getUnreadCount() async -> Int {
        await shared.getUnreadCount()
    }

    /// Subscribes to live unread count changes.
    @discardableResult
    public static func onUnreadCountChange(
        _ handler: @escaping @MainActor (Int) -> Void
    ) -> AlbusSubscription {
        shared.onUnreadCountChange(handler)
    }

    /// Refreshes the unread count when the app enters the foreground.
    @discardableResult
    public static func handleAppForeground() async -> Int {
        await shared.handleAppForeground()
    }

    /// Registers the raw APNs `deviceToken: Data` delivered to `AppDelegate`.
    @discardableResult
    public static func setPushToken(
        _ token: Data,
        appId: String,
        environment: AlbusPushEnvironment = .production
    ) async throws -> AlbusPushRegistrationResult {
        try await shared.setPushToken(token, appId: appId, environment: environment)
    }

    /// Registers a hex-encoded APNs device token string.
    @discardableResult
    public static func setPushToken(
        _ token: String,
        appId: String,
        environment: AlbusPushEnvironment = .production
    ) async throws -> AlbusPushRegistrationResult {
        try await shared.setPushToken(token, appId: appId, environment: environment)
    }

    /// Returns `true` when the notification payload originated from Albus / Quills.
    nonisolated public static func isAlbusPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        AlbusPush.isAlbusPush(userInfo)
    }

    /// Handles a tapped push notification payload and presents the corresponding conversation.
    @discardableResult
    public static func handlePush(_ payload: AlbusPushPayload) async -> Bool {
        await shared.handlePush(payload)
    }

    /// Handles a tapped push notification and presents the corresponding conversation.
    @discardableResult
    public static func handlePush(_ userInfo: [AnyHashable: Any]) async -> Bool {
        await shared.handlePush(userInfo)
    }

    /// Returns `false` to suppress foreground banners when the user is already viewing the
    /// matching conversation in the messenger, and `true` otherwise.
    public static func shouldShowForeground(_ payload: AlbusPushPayload) -> Bool {
        shared.shouldShowForeground(payload)
    }

    /// Returns `false` to suppress foreground banners when the user is already viewing the
    /// matching conversation in the messenger, and `true` otherwise.
    public static func shouldShowForeground(_ userInfo: [AnyHashable: Any]) -> Bool {
        shared.shouldShowForeground(userInfo)
    }

    /// Updates the BCP-47 locale override.
    public static func setLocale(_ locale: String) {
        shared.setLocale(locale)
    }

    /// Updates the color theme override.
    public static func setTheme(_ theme: AlbusTheme) {
        shared.setTheme(theme)
    }

    /// Merges custom customer metadata attributes (pass `nil` values to clear keys).
    public static func setMetadata(_ metadata: [String: String?]) {
        shared.setMetadata(metadata)
    }

    /// Subscribes to an SDK event channel.
    @discardableResult
    public static func on(
        _ event: AlbusEventName,
        handler: @escaping @MainActor (AlbusEvent) -> Void
    ) -> AlbusSubscription {
        shared.on(event, handler: handler)
    }

    /// Removes all listeners for the specified event channel.
    public static func off(_ event: AlbusEventName) {
        shared.off(event)
    }
}
