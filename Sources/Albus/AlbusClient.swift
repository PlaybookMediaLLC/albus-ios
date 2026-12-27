import Foundation
import os

#if canImport(UIKit)
import UIKit
#endif

/// Instantiable controller backing the Albus iOS SDK.
///
/// Use `Albus` (the shared singleton facade) in app code, or instantiate `AlbusClient` directly
/// in tests for isolated state and dependency injection.
@MainActor
public final class AlbusClient {
    private static let logger = Logger(subsystem: "com.playbookmedia.albus.sdk", category: "Albus")
    private static let sensitiveKeyFragments = ["token", "secret", "key", "auth"]

    private var configuration: AlbusConfiguration?
    private var api: AlbusAPIClient?
    private var store: AlbusSessionStore?
    private var session: AlbusStoredSession?
    private var pushRecord: AlbusStoredPushRecord?
    private var visible: Bool = false
    private var mountedURL: URL?
    private var presentOptions: AlbusPresentOptions?
    private var activeConversationId: String?
    private var unreadCount: Int = 0
    private var locale: String?
    private var theme: AlbusTheme?
    private var metadata: [String: String?]?
    private var workspaceSlug: String?

    private let slugTaskBox = CancellableTaskBox<String?>()
    private var authGeneration: UInt64 = 0

    private let commands = WebViewCommandQueue()
    private var eventListeners: [AlbusEventName: [UUID: @MainActor (AlbusEvent) -> Void]] = [:]
    private var snapshotListeners: [UUID: @MainActor () -> Void] = [:]
    private let now: @Sendable () -> Date

    public init(now: @escaping @Sendable () -> Date = { Date() }) {
        self.now = now
    }

    deinit {
        slugTaskBox.cancel()
    }

    // MARK: - Configuration & Read-Only State

    /// Canonical origin (`scheme://host[:port]`) of the configured Albus instance, if configured.
    public var instanceOrigin: String? {
        api?.instanceOrigin
    }

    /// Configured workspace identifier, if configured.
    public var workspace: String? {
        api?.workspace
    }

    /// Canonical workspace slug resolved from `/config.json`, if fetched.
    public var resolvedWorkspaceSlug: String? {
        workspaceSlug
    }

    /// Current unread message count.
    public var currentUnreadCount: Int {
        unreadCount
    }

    /// Configures the SDK with an instance URL, workspace, and optional storage/networking overrides.
    ///
    /// Defaults to `KeychainSessionStorage` when `configuration.storage` is `nil` and starts
    /// background resolution of the canonical `workspaceSlug` from `/config.json`.
    public func configure(_ configuration: AlbusConfiguration) throws {
        let apiClient = try AlbusAPIClient(configuration: configuration, now: now)
        let storage: any AlbusSessionStorage = configuration.storage ?? KeychainSessionStorage()
        let sessionStore = AlbusSessionStore(
            storage: storage,
            origin: apiClient.instanceOrigin,
            workspace: apiClient.workspace,
            now: now
        )

        slugTaskBox.cancel()
        authGeneration &+= 1

        self.configuration = configuration
        self.api = apiClient
        self.store = sessionStore
        self.session = nil
        self.pushRecord = nil
        self.visible = false
        self.mountedURL = nil
        self.presentOptions = nil
        self.activeConversationId = nil
        self.unreadCount = 0
        self.locale = configuration.locale
        self.theme = configuration.theme
        self.metadata = nil
        self.workspaceSlug = nil
        self.commands.reset()

        let task = Task { [weak self, apiClient] in
            let slug = await apiClient.fetchWorkspaceSlug()
            guard let self, self.api === apiClient else { return slug }
            if let slug {
                self.workspaceSlug = slug
            }
            return slug
        }
        self.slugTaskBox.set(task)

        log("configured", details: [
            "workspace": apiClient.workspace,
            "origin": apiClient.instanceOrigin,
        ])
        notifySnapshotListeners()
    }

    // MARK: - Authentication & Session Lifecycle

    /// Exchanges a backend-signed customer identity JWT (`ssoToken`) for an identified session.
    ///
    /// Never sign `ssoToken` inside the iOS app. If an anonymous session exists, its token is
    /// forwarded in both the `Authorization: Bearer` header and JSON `previousToken` field so
    /// existing conversations merge into the identified profile. Any stored push token is
    /// automatically re-registered under the identified session.
    @discardableResult
    public func identify(ssoToken: String) async -> AlbusIdentifyResult {
        guard let api, let store else {
            let message = AlbusError.notConfigured.localizedDescription
            let result = AlbusIdentifyResult(success: false, user: nil, error: message)
            emit(.identify(success: false, user: nil, anonymous: false, error: message))
            emit(.error(code: "NOT_CONFIGURED", message: message))
            return result
        }

        let trimmed = ssoToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let error = "ssoToken is required"
            let result = AlbusIdentifyResult(success: false, user: nil, error: error)
            emit(.identify(success: false, user: nil, anonymous: false, error: error))
            return result
        }

        let existing = self.session ?? store.loadSession()
        let previousToken = (existing != nil && existing?.identified == false) ? existing?.token : nil
        let startGeneration = authGeneration

        do {
            let identified = try await api.identify(ssoToken: trimmed, previousToken: previousToken)
            guard self.api === api, self.authGeneration == startGeneration else {
                let error = "Session state changed during identify"
                let result = AlbusIdentifyResult(success: false, user: nil, error: error)
                emit(.identify(success: false, user: nil, anonymous: false, error: error))
                return result
            }

            let newSession = AlbusStoredSession(
                token: identified.token,
                identified: true,
                user: identified.user,
                savedAt: now()
            )
            authGeneration &+= 1
            let identifiedGeneration = authGeneration
            store.saveSession(newSession)
            self.session = newSession

            commands.sendIfReady(.session(token: newSession.token, user: newSession.user))
            log("identified customer", details: [
                "mergedAnonymous": String(previousToken != nil),
            ])

            let result = AlbusIdentifyResult(success: true, user: identified.user)
            emit(.identify(success: true, user: identified.user, anonymous: false, error: nil))
            notifySnapshotListeners()

            if let storedPush = self.pushRecord ?? store.loadPush() {
                self.pushRecord = storedPush
                _ = try? await api.registerPushDevice(
                    token: newSession.token,
                    deviceToken: storedPush.token,
                    appId: storedPush.appId,
                    environment: storedPush.environment
                )
            }

            if self.api === api, self.authGeneration == identifiedGeneration {
                _ = await getUnreadCount()
            }
            return result
        } catch {
            let message = error.localizedDescription
            let result = AlbusIdentifyResult(success: false, user: nil, error: message)
            emit(.identify(success: false, user: nil, anonymous: false, error: message))
            emit(.error(code: "IDENTIFY_FAILED", message: message))
            return result
        }
    }

    /// Unregisters the device push token, revokes the active widget session on the server,
    /// clears stored session credentials, dismisses the messenger if open, clears pending
    /// WebView commands, and resets the unread count to `0`.
    public func logout() async {
        guard let api, let store else { return }

        let activeSession = self.session ?? store.loadSession()
        let storedPush = self.pushRecord ?? store.loadPush()

        // Advance generation and wipe local state synchronously BEFORE network teardown so
        // in-flight requests cannot resurrect or overwrite Keychain/session state.
        authGeneration &+= 1
        store.clearSession()

        let wasVisible = self.visible
        self.session = nil
        self.presentOptions = nil
        clearVisibleState()
        commands.sendIfReady(.session(token: nil))
        commands.clearPending()
        setUnreadCount(0)

        if wasVisible {
            emit(.close)
        }
        log("logged out")
        notifySnapshotListeners()

        if let activeSession, let storedPush {
            _ = try? await api.unregisterPushDevice(
                token: activeSession.token,
                deviceToken: storedPush.token
            )
        }
        if let activeSession {
            await api.revokeSession(token: activeSession.token)
        }
    }

    // MARK: - Messenger Presentation & Controls

    /// Marks the messenger visible and opens the requested destination.
    ///
    /// If the messenger WebView is already mounted and ready, sends a `QuillsNative.receive`
    /// `open` command without reloading the WebView.
    public func present(_ options: AlbusPresentOptions = AlbusPresentOptions()) {
        guard api != nil else {
            emit(.error(code: "NOT_CONFIGURED", message: AlbusError.notConfigured.localizedDescription))
            return
        }

        let wasVisible = self.visible
        self.presentOptions = options
        self.activeConversationId = options.conversationId
        self.visible = true

        if !wasVisible || self.mountedURL == nil {
            self.mountedURL = computeMountedURL()
        } else {
            commands.sendIfReady(.open(options))
        }

        emit(.open(options))
        notifySnapshotListeners()
    }

    /// Dismisses the messenger if currently visible.
    public func dismiss() {
        guard self.visible else { return }
        clearVisibleState()
        commands.sendIfReady(.close)
        emit(.close)
        notifySnapshotListeners()
    }

    /// Updates the active BCP-47 locale and forwards it to the WebView if ready.
    public func setLocale(_ locale: String) {
        self.locale = locale
        commands.sendIfReady(.locale(locale))
    }

    /// Updates the theme override and forwards it to the WebView if ready.
    public func setTheme(_ theme: AlbusTheme) {
        self.theme = theme
        commands.sendIfReady(.theme(theme))
    }

    /// Merges custom metadata attributes (use `nil` values to clear keys) and forwards to WebView.
    public func setMetadata(_ patch: [String: String?]) {
        var merged = self.metadata ?? [:]
        for (key, value) in patch {
            merged.updateValue(value, forKey: key)
        }
        self.metadata = merged
        commands.sendIfReady(.metadata(merged))
    }

    // MARK: - Unread Count & App Foreground

    /// Fetches the current unread count for the active session, recovering expired anonymous
    /// sessions once or emitting `SESSION_EXPIRED` for expired identified sessions.
    @discardableResult
    public func getUnreadCount() async -> Int {
        guard let api, let store else { return unreadCount }

        let active = self.session ?? store.loadSession()
        guard let active else {
            self.session = nil
            return unreadCount
        }

        let startGeneration = authGeneration
        do {
            let count = try await api.getUnreadCount(token: active.token)
            guard self.api === api, self.authGeneration == startGeneration else {
                return unreadCount
            }
            self.session = active
            setUnreadCount(count)
            return count
        } catch let error as AlbusError where isUnauthorized(error) {
            guard self.api === api, self.authGeneration == startGeneration else {
                return unreadCount
            }
            store.clearSession()
            self.session = nil

            if active.identified {
                emitSessionExpired()
                notifySnapshotListeners()
                return unreadCount
            }

            do {
                let (fresh, _, stale) = try await ensureActiveSession(
                    api: api,
                    store: store,
                    current: nil,
                    expectedGeneration: startGeneration
                )
                guard !stale, self.api === api, self.authGeneration == startGeneration else {
                    return unreadCount
                }
                self.session = fresh
                let count = try await api.getUnreadCount(token: fresh.token)
                guard self.api === api, self.authGeneration == startGeneration else {
                    return unreadCount
                }
                setUnreadCount(count)
                return count
            } catch {
                return unreadCount
            }
        } catch {
            if self.api === api, self.authGeneration == startGeneration {
                self.session = active
            }
            return unreadCount
        }
    }

    /// Subscribes to live unread count changes.
    @discardableResult
    public func onUnreadCountChange(
        _ handler: @escaping @MainActor (Int) -> Void
    ) -> AlbusSubscription {
        on(.unread) { event in
            if case .unread(let count) = event {
                handler(count)
            }
        }
    }

    /// Refreshes the unread count when the host app enters the foreground.
    @discardableResult
    public func handleAppForeground() async -> Int {
        await getUnreadCount()
    }

    // MARK: - APNs Push Notifications

    /// Registers a raw APNs `deviceToken: Data` received in
    /// `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)`.
    @discardableResult
    public func setPushToken(
        _ token: Data,
        appId: String,
        environment: AlbusPushEnvironment = .production
    ) async throws -> AlbusPushRegistrationResult {
        let hex = AlbusPush.hexToken(from: token)
        return try await setPushToken(hex, appId: appId, environment: environment)
    }

    /// Registers an APNs hex device token for the active widget session (minting an anonymous
    /// session if none exists) with 401 session recovery.
    @discardableResult
    public func setPushToken(
        _ token: String,
        appId: String,
        environment: AlbusPushEnvironment = .production
    ) async throws -> AlbusPushRegistrationResult {
        guard let api, let store else {
            throw AlbusError.notConfigured
        }

        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AlbusError.invalidPushToken("push token must be a non-empty string")
        }

        let record = AlbusStoredPushRecord(
            token: trimmed,
            provider: "apns",
            appId: appId,
            environment: environment
        )
        store.savePush(record)
        self.pushRecord = record

        let startGeneration = authGeneration
        let (activeSession, _, stale) = try await ensureActiveSession(
            api: api,
            store: store,
            current: self.session,
            expectedGeneration: startGeneration
        )
        guard !stale, self.api === api, self.authGeneration == startGeneration else {
            guard self.api === api, let currentSession = self.session else {
                throw AlbusError.sessionExpired
            }
            let currentGen = authGeneration
            let result = try await api.registerPushDevice(
                token: currentSession.token,
                deviceToken: trimmed,
                appId: appId,
                environment: environment
            )
            if self.api === api, self.authGeneration == currentGen {
                notifySnapshotListeners()
            }
            log("registered push device", details: [
                "provider": "apns",
                "pushConfigured": String(result.pushConfigured),
            ])
            return result
        }
        self.session = activeSession

        do {
            let result = try await api.registerPushDevice(
                token: activeSession.token,
                deviceToken: trimmed,
                appId: appId,
                environment: environment
            )
            if self.api === api, self.authGeneration == startGeneration {
                notifySnapshotListeners()
            }
            log("registered push device", details: [
                "provider": "apns",
                "pushConfigured": String(result.pushConfigured),
            ])
            return result
        } catch let error as AlbusError where isUnauthorized(error) {
            // If authGeneration changed concurrently (e.g. identify() merged and invalidated the
            // old anonymous token, or logout() ran), NEVER wipe Keychain or self.session.
            guard self.api === api, self.authGeneration == startGeneration else {
                if self.api === api, let currentSession = self.session {
                    let currentGen = authGeneration
                    let retryResult = try await api.registerPushDevice(
                        token: currentSession.token,
                        deviceToken: trimmed,
                        appId: appId,
                        environment: environment
                    )
                    if self.api === api, self.authGeneration == currentGen {
                        notifySnapshotListeners()
                    }
                    log("registered push device", details: [
                        "provider": "apns",
                        "pushConfigured": String(retryResult.pushConfigured),
                    ])
                    return retryResult
                }
                throw error
            }

            store.clearSession()
            self.session = nil

            if activeSession.identified {
                emitSessionExpired()
                notifySnapshotListeners()
                throw AlbusError.sessionExpired
            }

            let (fresh, _, freshStale) = try await ensureActiveSession(
                api: api,
                store: store,
                current: nil,
                expectedGeneration: startGeneration
            )
            guard !freshStale, self.api === api, self.authGeneration == startGeneration else {
                throw error
            }
            self.session = fresh
            let result = try await api.registerPushDevice(
                token: fresh.token,
                deviceToken: trimmed,
                appId: appId,
                environment: environment
            )
            if self.api === api, self.authGeneration == startGeneration {
                notifySnapshotListeners()
            }
            log("registered push device", details: [
                "provider": "apns",
                "pushConfigured": String(result.pushConfigured),
            ])
            return result
        }
    }

    /// Returns `true` when the APNs/FCM notification payload belongs to Albus / Quills.
    nonisolated public func isAlbusPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        AlbusPush.isAlbusPush(userInfo)
    }

    /// Handles a parsed `AlbusPushPayload`, awaiting canonical `workspaceSlug` resolution from
    /// `/config.json` when needed, and presenting the referenced conversation.
    @discardableResult
    public func handlePush(_ payload: AlbusPushPayload) async -> Bool {
        guard api != nil else { return false }
        if !matchesWorkspace(payload.workspace), let slugTask = slugTaskBox.current() {
            _ = await slugTask.value
        }
        guard matchesWorkspace(payload.workspace) else { return false }

        present(AlbusPresentOptions(view: .messages, conversationId: payload.conversationId))
        if self.session != nil || self.store?.loadSession() != nil {
            Task { [weak self] in
                _ = await self?.getUnreadCount()
            }
        }
        return true
    }

    /// Handles a tapped push notification, awaiting canonical `workspaceSlug` resolution from
    /// `/config.json` when needed, and presenting the referenced conversation.
    @discardableResult
    public func handlePush(_ userInfo: [AnyHashable: Any]) async -> Bool {
        guard let parsed = AlbusPush.parse(userInfo) else { return false }
        return await handlePush(parsed)
    }

    /// Returns `false` to suppress foreground banners when the messenger is already open on the
    /// same conversation, and `true` otherwise.
    public func shouldShowForeground(_ payload: AlbusPushPayload) -> Bool {
        AlbusPush.shouldShowForeground(
            payload,
            isOpen: visible,
            activeConversationId: activeConversationId,
            workspace: api?.workspace,
            workspaceSlug: workspaceSlug
        )
    }

    /// Returns `false` to suppress foreground banners when the messenger is already open on the
    /// same conversation, and `true` otherwise.
    public func shouldShowForeground(_ userInfo: [AnyHashable: Any]) -> Bool {
        AlbusPush.shouldShowForeground(
            userInfo,
            isOpen: visible,
            activeConversationId: activeConversationId,
            workspace: api?.workspace,
            workspaceSlug: workspaceSlug
        )
    }

    // MARK: - Events

    /// Subscribes to an SDK event channel and returns a cancellable `AlbusSubscription`.
    @discardableResult
    public func on(
        _ event: AlbusEventName,
        handler: @escaping @MainActor (AlbusEvent) -> Void
    ) -> AlbusSubscription {
        let id = UUID()
        eventListeners[event, default: [:]][id] = handler
        return AlbusSubscription { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.removeEventListener(event: event, id: id)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.removeEventListener(event: event, id: id)
                }
            }
        }
    }

    /// Removes all listeners for the specified event channel.
    public func off(_ event: AlbusEventName) {
        eventListeners.removeValue(forKey: event)
    }

    // MARK: - WebView Bridge & Snapshot Coordination

    /// Returns an immutable snapshot of current messenger UI and session state.
    public func snapshot() -> AlbusMessengerSnapshot {
        AlbusMessengerSnapshot(
            configured: api != nil,
            visible: visible,
            presentOptions: presentOptions,
            unreadCount: unreadCount,
            url: mountedURL ?? computeMountedURL(),
            instanceOrigin: api?.instanceOrigin,
            session: session
        )
    }

    /// Subscribes to state snapshot updates (used internally by UI views and tests).
    @discardableResult
    public func subscribeSnapshot(
        _ listener: @escaping @MainActor () -> Void
    ) -> AlbusSubscription {
        let id = UUID()
        snapshotListeners[id] = listener
        return AlbusSubscription { [weak self] in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.snapshotListeners.removeValue(forKey: id)
                }
            } else {
                Task { @MainActor [weak self] in
                    _ = self?.snapshotListeners.removeValue(forKey: id)
                }
            }
        }
    }

    /// Attaches a mounted WebView host to receive `QuillsNative.receive(...)` commands.
    public func attachWebView(_ host: (any AlbusWebViewHost)?) {
        commands.attach(host)
    }

    /// Detaches the WebView host if it is the currently attached instance.
    public func detachWebView(_ host: any AlbusWebViewHost) {
        commands.detach(host)
    }

    /// Returns `true` if `host` is the currently attached active WebView host.
    public func isAttachedWebView(_ host: any AlbusWebViewHost) -> Bool {
        commands.isAttached(host)
    }

    /// Validates and routes an inbound message from `window.webkit.messageHandlers.quills`.
    public func handleWebViewMessage(
        rawData: String,
        sourceURL: URL?,
        isMainFrame: Bool,
        onOpenExternalURL: (@MainActor (URL) -> Void)? = nil
    ) {
        guard let api else { return }
        guard let event = parseWebViewBridgeMessage(
            rawData: rawData,
            sourceURL: sourceURL,
            isMainFrame: isMainFrame,
            instanceOrigin: api.instanceOrigin
        ) else {
            log("rejected bridge message from untrusted origin or malformed JSON")
            return
        }

        switch event {
        case .ready:
            commands.markReady()
            emit(.ready)
            Task { [weak self] in
                await self?.syncSessionToWebView()
            }

        case .open(let options):
            if let conversationId = options.conversationId, !conversationId.isEmpty {
                self.activeConversationId = conversationId
            }

        case .close:
            guard self.visible else { return }
            clearVisibleState()
            emit(.close)
            notifySnapshotListeners()

        case .unread(let count):
            setUnreadCount(count)

        case .identify(let success, let user, let anonymous, let error):
            if error == "SESSION_EXPIRED" {
                let expectedGeneration = authGeneration
                Task { [weak self] in
                    await self?.handleBridgeSessionExpired(expectedGeneration: expectedGeneration)
                }
            } else {
                emit(.identify(success: success, user: user, anonymous: anonymous, error: error))
            }

        case .error(let code, let message):
            emit(.error(code: code, message: message))

        case .navigate(let urlString):
            guard urlString != "about:blank",
                  classifyWebViewNavigation(urlString: urlString, instanceOrigin: api.instanceOrigin) != .block,
                  let targetURL = URL(string: urlString)
            else {
                return
            }
            if let onOpenExternalURL {
                onOpenExternalURL(targetURL)
            } else {
                openExternalURL(targetURL)
            }
        }
    }

    /// Opens an external `http(s)` URL using the configured callback or OS browser.
    public func openExternalURL(_ url: URL) {
        if let customHandler = configuration?.onOpenExternalURL {
            customHandler(url)
            return
        }
        #if canImport(UIKit)
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        #endif
    }

    // MARK: - Internal Helpers

    internal static func scrubDebugDetails(_ details: [String: String]) -> [String: String] {
        details.filter { key, _ in
            let lowered = key.lowercased()
            return !sensitiveKeyFragments.contains { lowered.contains($0) }
        }
    }

    private func log(_ message: String, details: [String: String] = [:]) {
        guard configuration?.debug == true else { return }
        let scrubbed = Self.scrubDebugDetails(details)
        if let customLogger = configuration?.debugLogger {
            customLogger(message, scrubbed)
        } else if scrubbed.isEmpty {
            Self.logger.debug("[Albus] \(message, privacy: .public)")
        } else {
            let summary = scrubbed.keys.sorted().map { "\($0)=\(scrubbed[$0] ?? "")" }.joined(separator: " ")
            Self.logger.debug("[Albus] \(message, privacy: .public) \(summary, privacy: .public)")
        }
    }

    private func ensureActiveSession(
        api: AlbusAPIClient,
        store: AlbusSessionStore,
        current: AlbusStoredSession?,
        expectedGeneration: UInt64
    ) async throws -> (session: AlbusStoredSession, minted: Bool, stale: Bool) {
        if let current {
            return (current, false, false)
        }
        if let loaded = store.loadSession() {
            return (loaded, false, false)
        }
        let token = try await api.mintAnonymousSession()
        guard self.api === api, self.authGeneration == expectedGeneration else {
            let discarded = AlbusStoredSession(
                token: token,
                identified: false,
                user: nil,
                savedAt: now()
            )
            return (discarded, true, true)
        }
        let minted = AlbusStoredSession(
            token: token,
            identified: false,
            user: nil,
            savedAt: now()
        )
        store.saveSession(minted)
        return (minted, true, false)
    }

    private func syncSessionToWebView() async {
        guard let api, let store else { return }
        let startGeneration = authGeneration
        do {
            let (activeSession, minted, stale) = try await ensureActiveSession(
                api: api,
                store: store,
                current: self.session,
                expectedGeneration: startGeneration
            )
            guard !stale, self.api === api, self.authGeneration == startGeneration, self.commands.isReady else {
                return
            }
            self.session = activeSession
            if minted {
                log("minted anonymous session")
            }
            notifySnapshotListeners()
            enqueueInitialSessionCommands(session: activeSession)
        } catch {
            guard self.api === api, self.authGeneration == startGeneration else { return }
            emit(.error(code: "SESSION_INIT_FAILED", message: error.localizedDescription))
        }
    }

    private func handleBridgeSessionExpired(expectedGeneration: UInt64) async {
        guard let api, let store else { return }
        guard self.api === api, self.authGeneration == expectedGeneration, self.commands.isReady else {
            return
        }
        guard let active = self.session ?? store.loadSession() else {
            return
        }

        authGeneration &+= 1
        self.session = nil
        store.clearSession()

        if active.identified {
            emitSessionExpired()
            notifySnapshotListeners()
            return
        }

        await syncSessionToWebView()
    }

    private func enqueueInitialSessionCommands(session: AlbusStoredSession) {
        commands.clearPending()
        commands.send(.session(
            token: session.token,
            user: session.identified ? session.user : nil
        ))
        if let locale {
            commands.send(.locale(locale))
        }
        if let theme {
            commands.send(.theme(theme))
        }
        if let metadata {
            commands.send(.metadata(metadata))
        }
        if let presentOptions {
            commands.send(.open(presentOptions))
        }
        commands.flush()
    }

    private func computeMountedURL() -> URL? {
        guard let api else { return nil }
        return api.nativeHostURL(options: AlbusNativeHostURLOptions(
            locale: locale,
            theme: theme,
            product: configuration?.product,
            mode: configuration?.mode,
            initial: presentOptions
        ))
    }

    private func clearVisibleState() {
        visible = false
        mountedURL = nil
        activeConversationId = nil
    }

    private func matchesWorkspace(_ payloadWorkspace: String) -> Bool {
        AlbusPush.matchesWorkspace(
            payloadWorkspace,
            configured: api?.workspace,
            resolvedSlug: workspaceSlug
        )
    }

    private func setUnreadCount(_ next: Int) {
        let normalized = max(0, next)
        guard normalized != unreadCount else { return }
        unreadCount = normalized
        emit(.unread(count: normalized))
        notifySnapshotListeners()
    }

    private func emitSessionExpired() {
        emit(.error(
            code: "SESSION_EXPIRED",
            message: AlbusError.sessionExpired.localizedDescription
        ))
    }

    private func isUnauthorized(_ error: AlbusError) -> Bool {
        if case .httpError(let statusCode, _) = error {
            return statusCode == 401
        }
        return false
    }

    private func emit(_ event: AlbusEvent) {
        guard let listeners = eventListeners[event.name], !listeners.isEmpty else { return }
        for handler in Array(listeners.values) {
            handler(event)
        }
    }

    private func removeEventListener(event: AlbusEventName, id: UUID) {
        eventListeners[event]?.removeValue(forKey: id)
        if eventListeners[event]?.isEmpty == true {
            eventListeners.removeValue(forKey: event)
        }
    }

    private func notifySnapshotListeners() {
        for listener in Array(snapshotListeners.values) {
            listener()
        }
    }
}

private final class CancellableTaskBox<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Value, Never>?

    func set(_ newTask: Task<Value, Never>?) {
        let previous: Task<Value, Never>? = lock.withLock {
            let old = task
            task = newTask
            return old
        }
        previous?.cancel()
    }

    func current() -> Task<Value, Never>? {
        lock.withLock { task }
    }

    func cancel() {
        set(nil)
    }
}
