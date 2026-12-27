#if canImport(WebKit) && canImport(UIKit)
import UIKit
import WebKit

/// Weak proxy preventing retain cycles between `WKUserContentController` and the view controller.
private final class WeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
    private weak var delegate: (any WKScriptMessageHandler)?

    init(delegate: any WKScriptMessageHandler) {
        self.delegate = delegate
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        delegate?.userContentController(userContentController, didReceive: message)
    }
}

/// Thread-safe holder allowing `AlbusMessengerViewController.deinit` (nonisolated in Swift 6)
/// to deterministically tear down subscriptions, NotificationCenter observers, and script handlers.
private final class WebViewLifecycleResources: @unchecked Sendable {
    private let lock = NSLock()
    private var closeSubscription: AlbusSubscription?
    private var foregroundObserver: NSObjectProtocol?
    private var userContentController: WKUserContentController?
    private let handlerName: String

    init(handlerName: String) {
        self.handlerName = handlerName
    }

    func setCloseSubscription(_ subscription: AlbusSubscription?) {
        let previous: AlbusSubscription? = lock.withLock {
            let old = closeSubscription
            closeSubscription = subscription
            return old
        }
        previous?.cancel()
    }

    func setForegroundObserver(_ observer: NSObjectProtocol?) {
        let previous: NSObjectProtocol? = lock.withLock {
            let old = foregroundObserver
            foregroundObserver = observer
            return old
        }
        if let previous {
            NotificationCenter.default.removeObserver(previous)
        }
    }

    func hasForegroundObserver() -> Bool {
        lock.withLock { foregroundObserver != nil }
    }

    func setUserContentController(_ controller: WKUserContentController?) {
        lock.withLock { userContentController = controller }
    }

    func teardown() {
        let (sub, obs, controller): (AlbusSubscription?, NSObjectProtocol?, WKUserContentController?) = lock.withLock {
            let values = (closeSubscription, foregroundObserver, userContentController)
            closeSubscription = nil
            foregroundObserver = nil
            userContentController = nil
            return values
        }

        sub?.cancel()
        if let obs {
            NotificationCenter.default.removeObserver(obs)
        }
        if let controller {
            let name = handlerName
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    controller.removeScriptMessageHandler(forName: name)
                }
            } else {
                Task { @MainActor in
                    controller.removeScriptMessageHandler(forName: name)
                }
            }
        }
    }
}

/// Hardened `WKWebView` view controller hosting the Albus `/widget/native` messenger.
///
/// Security guarantees:
/// - Registers `WKScriptMessageHandler` under `"quills"` via a weak proxy (no retain cycle).
/// - Fail-closed `securityOrigin`, `request.url`, and `isMainFrame` validation on every inbound bridge message.
/// - Navigation restricted strictly to `about:blank` and the configured `instanceOrigin`.
/// - External `http(s)` links, popup targets, and `"navigate"` events route to `onOpenExternalURL` or OS browser.
/// - Keeps the initial WebView URL stable once loaded; subsequent updates use `QuillsNative.receive`.
@MainActor
public final class AlbusMessengerViewController: UIViewController,
    WKNavigationDelegate,
    WKUIDelegate,
    WKScriptMessageHandler,
    UIAdaptivePresentationControllerDelegate,
    AlbusWebViewHost
{
    /// Exact message handler name expected by `packages/widget/src/native/host.ts`.
    public static let scriptMessageHandlerName = "quills"

    public let client: AlbusClient
    private let initialOptions: AlbusPresentOptions?
    private let onOpenExternalURL: (@MainActor (URL) -> Void)?
    private let onDismiss: (@MainActor () -> Void)?

    private let resources = WebViewLifecycleResources(handlerName: AlbusMessengerViewController.scriptMessageHandlerName)
    private var webView: WKWebView?
    private var loadedURL: URL?
    private var isCleanedUp = false
    private var hasNotifiedDismiss = false

    public init(
        client: AlbusClient? = nil,
        initialOptions: AlbusPresentOptions? = nil,
        onOpenExternalURL: (@MainActor (URL) -> Void)? = nil,
        onDismiss: (@MainActor () -> Void)? = nil
    ) {
        self.client = client ?? Albus.shared
        self.initialOptions = initialOptions
        self.onOpenExternalURL = onOpenExternalURL
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported; use init(client:initialOptions:onOpenExternalURL:onDismiss:)")
    }

    deinit {
        resources.teardown()
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        let contentController = WKUserContentController()
        contentController.add(
            WeakScriptMessageHandler(delegate: self),
            name: Self.scriptMessageHandlerName
        )

        let config = WKWebViewConfiguration()
        config.userContentController = contentController
        config.allowsInlineMediaPlayback = true
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.defaultWebpagePreferences.allowsContentJavaScript = true

        let wkWebView = WKWebView(frame: .zero, configuration: config)
        wkWebView.navigationDelegate = self
        wkWebView.uiDelegate = self
        wkWebView.translatesAutoresizingMaskIntoConstraints = false
        wkWebView.scrollView.contentInsetAdjustmentBehavior = .automatic

        view.addSubview(wkWebView)
        NSLayoutConstraint.activate([
            wkWebView.topAnchor.constraint(equalTo: view.topAnchor),
            wkWebView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wkWebView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            wkWebView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        resources.setUserContentController(contentController)
        self.webView = wkWebView

        let currentSnapshot = client.snapshot()
        if let initialOptions {
            // Preserve an existing push/deep-link conversationId when mounting a generic sheet view.
            let preservesExistingDeepLink = currentSnapshot.visible
                && currentSnapshot.presentOptions?.conversationId != nil
                && initialOptions.conversationId == nil
            if !preservesExistingDeepLink {
                client.present(initialOptions)
            }
        } else if !currentSnapshot.visible {
            client.present()
        }

        client.attachWebView(self)
        subscribeToCloseEvents()
        loadInitialURLIfNeeded()
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if parent == nil, presentationController?.delegate == nil {
            presentationController?.delegate = self
        }
        client.attachWebView(self)
        startObservingForeground()
        loadInitialURLIfNeeded()
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stopObservingForeground()
    }

    public override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        let isDismissingHierarchy = sequence(first: self as UIViewController, next: \.parent).contains {
            $0.isBeingDismissed || $0.isMovingFromParent
        }
        if isDismissingHierarchy {
            handleHostDismissal()
        }
    }

    // MARK: - UIAdaptivePresentationControllerDelegate

    public func presentationControllerDidDismiss(_ presentationController: UIPresentationController) {
        handleHostDismissal()
    }

    /// Synchronizes SDK visibility, fires `onDismiss` once, and tears down resources when the
    /// hosting modal sheet, navigation container, or SwiftUI view is dismissed.
    public func handleHostDismissal() {
        let wasActiveHost = client.isAttachedWebView(self)
        let stillVisible = client.snapshot().visible
        notifyDismissOnce()
        if wasActiveHost && stillVisible {
            client.dismiss()
        }
        detachAndCleanup()
    }

    /// Detaches from the client, removes the script message handler, and releases subscriptions.
    public func detachAndCleanup() {
        guard !isCleanedUp else { return }
        isCleanedUp = true

        client.detachWebView(self)
        resources.teardown()
        webView?.navigationDelegate = nil
        webView?.uiDelegate = nil
    }

    // MARK: - AlbusWebViewHost

    public func evaluateAlbusJavaScript(_ script: String) {
        webView?.evaluateJavaScript(script, completionHandler: nil)
    }

    // MARK: - WKScriptMessageHandler

    public func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage
    ) {
        guard message.name == Self.scriptMessageHandlerName,
              let rawData = message.body as? String
        else {
            return
        }

        let frameInfo = message.frameInfo
        let securityOriginURL = AlbusOrigin.url(
            fromSecurityOriginProtocol: frameInfo.securityOrigin.protocol,
            host: frameInfo.securityOrigin.host,
            port: frameInfo.securityOrigin.port
        )
        let verifiedSourceURL = resolveVerifiedBridgeSourceURL(
            securityOriginURL: securityOriginURL,
            requestURL: frameInfo.request.url,
            instanceOrigin: client.instanceOrigin
        )

        client.handleWebViewMessage(
            rawData: rawData,
            sourceURL: verifiedSourceURL,
            isMainFrame: frameInfo.isMainFrame,
            onOpenExternalURL: onOpenExternalURL
        )
    }

    // MARK: - WKNavigationDelegate

    public func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let instanceOrigin = client.instanceOrigin else {
            return .cancel
        }

        let decision = classifyWebViewNavigation(
            url: navigationAction.request.url,
            instanceOrigin: instanceOrigin
        )
        switch decision {
        case .allow:
            return .allow
        case .external:
            if navigationAction.targetFrame?.isMainFrame != false,
               let url = navigationAction.request.url
            {
                openExternal(url)
            }
            return .cancel
        case .block:
            return .cancel
        }
    }

    // MARK: - WKUIDelegate

    public func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let url = navigationAction.request.url,
              url.absoluteString != "about:blank",
              let instanceOrigin = client.instanceOrigin,
              classifyWebViewNavigation(url: url, instanceOrigin: instanceOrigin) != .block
        else {
            return nil
        }
        openExternal(url)
        return nil
    }

    // MARK: - Private Helpers

    private func loadInitialURLIfNeeded() {
        guard loadedURL == nil, let url = client.snapshot().url, let webView else {
            return
        }
        loadedURL = url
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        webView.load(request)
    }

    private func openExternal(_ url: URL) {
        if let onOpenExternalURL {
            onOpenExternalURL(url)
            return
        }
        client.openExternalURL(url)
    }

    private func notifyDismissOnce() {
        guard !hasNotifiedDismiss else { return }
        hasNotifiedDismiss = true
        onDismiss?()
    }

    private func subscribeToCloseEvents() {
        let subscription = client.on(.close) { [weak self] _ in
            guard let self else { return }
            self.notifyDismissOnce()
            if self.onDismiss == nil,
               self.presentingViewController?.presentedViewController === self,
               !self.isBeingDismissed
            {
                self.dismiss(animated: true)
            }
        }
        resources.setCloseSubscription(subscription)
    }

    private func startObservingForeground() {
        guard !resources.hasForegroundObserver() else { return }
        let observer = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                _ = await self?.client.handleAppForeground()
            }
        }
        resources.setForegroundObserver(observer)
    }

    private func stopObservingForeground() {
        resources.setForegroundObserver(nil)
    }
}

// MARK: - UIKit Presentation Helper

@MainActor
public extension Albus {
    /// Presents the Albus messenger modally from a UIKit view controller.
    ///
    /// If an `AlbusMessengerViewController` is already presented (directly or wrapped inside a
    /// `UINavigationController`), updates its destination via the native bridge without reloading.
    @discardableResult
    static func present(
        _ options: AlbusPresentOptions = AlbusPresentOptions(),
        from presentingViewController: UIViewController,
        animated: Bool = true,
        completion: (() -> Void)? = nil
    ) -> AlbusMessengerViewController {
        if let existing = findExistingMessenger(from: presentingViewController) {
            shared.present(options)
            completion?()
            return existing
        }

        let hostPresenter = topMostPresenter(from: presentingViewController)
        let controller = AlbusMessengerViewController(
            client: shared,
            initialOptions: options
        )
        controller.modalPresentationStyle = .pageSheet
        controller.presentationController?.delegate = controller
        hostPresenter.present(controller, animated: animated, completion: completion)
        return controller
    }

    private static func findExistingMessenger(
        from root: UIViewController
    ) -> AlbusMessengerViewController? {
        var current: UIViewController? = root
        while let vc = current {
            if let messenger = vc as? AlbusMessengerViewController, !messenger.isBeingDismissed {
                return messenger
            }
            if let nav = vc as? UINavigationController,
               let messenger = nav.viewControllers.first(where: { $0 is AlbusMessengerViewController }) as? AlbusMessengerViewController,
               !nav.isBeingDismissed
            {
                return messenger
            }
            current = vc.presentedViewController
        }
        return nil
    }

    private static func topMostPresenter(from root: UIViewController) -> UIViewController {
        var current = root
        while let presented = current.presentedViewController, !presented.isBeingDismissed {
            current = presented
        }
        return current
    }
}
#endif
