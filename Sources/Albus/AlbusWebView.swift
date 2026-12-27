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

/// Hardened `WKWebView` view controller hosting the Albus `/widget/native` messenger.
///
/// Security guarantees:
/// - Registers `WKScriptMessageHandler` under `"quills"` via a weak proxy (no retain cycle).
/// - Fail-closed origin and `isMainFrame` validation on every inbound bridge message.
/// - Navigation restricted strictly to `about:blank` and the configured `instanceOrigin`.
/// - External `http(s)` links and popup targets route to the OS browser or `onOpenExternalURL`.
/// - Keeps the initial WebView URL stable once loaded; subsequent updates use `QuillsNative.receive`.
@MainActor
public final class AlbusMessengerViewController: UIViewController,
    WKNavigationDelegate,
    WKUIDelegate,
    WKScriptMessageHandler,
    AlbusWebViewHost
{
    /// Exact message handler name expected by `packages/widget/src/native/host.ts`.
    public static let scriptMessageHandlerName = "quills"

    public let client: AlbusClient
    private let initialOptions: AlbusPresentOptions?
    private let onOpenExternalURL: (@MainActor @Sendable (URL) -> Void)?
    private let onDismiss: (@MainActor @Sendable () -> Void)?

    private var webView: WKWebView?
    private var userContentController: WKUserContentController?
    private var loadedURL: URL?
    private var closeSubscription: AlbusSubscription?
    private var foregroundObserver: NSObjectProtocol?
    private var isCleanedUp = false

    public init(
        client: AlbusClient = Albus.shared,
        initialOptions: AlbusPresentOptions? = nil,
        onOpenExternalURL: (@MainActor @Sendable (URL) -> Void)? = nil,
        onDismiss: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.client = client
        self.initialOptions = initialOptions
        self.onOpenExternalURL = onOpenExternalURL
        self.onDismiss = onDismiss
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    public required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported; use init(client:initialOptions:onOpenExternalURL:onDismiss:)")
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

        self.userContentController = contentController
        self.webView = wkWebView

        if let initialOptions {
            client.present(initialOptions)
        } else if !client.snapshot().visible {
            client.present()
        }

        client.attachWebView(self)
        subscribeToCloseEvents()
        loadInitialURLIfNeeded()
    }

    public override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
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
        if isBeingDismissed || isMovingFromParent {
            let stillVisible = client.snapshot().visible
            detachAndCleanup()
            if stillVisible {
                client.dismiss()
            }
        }
    }

    /// Detaches from the client, removes the script message handler, and releases subscriptions.
    public func detachAndCleanup() {
        guard !isCleanedUp else { return }
        isCleanedUp = true

        stopObservingForeground()
        closeSubscription?.cancel()
        closeSubscription = nil

        client.detachWebView(self)
        userContentController?.removeScriptMessageHandler(forName: Self.scriptMessageHandlerName)
        userContentController = nil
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
            isMainFrame: frameInfo.isMainFrame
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

    private func subscribeToCloseEvents() {
        closeSubscription?.cancel()
        closeSubscription = client.on(.close) { [weak self] _ in
            guard let self else { return }
            self.onDismiss?()
            if self.presentingViewController != nil && !self.isBeingDismissed {
                self.dismiss(animated: true)
            }
        }
    }

    private func startObservingForeground() {
        guard foregroundObserver == nil else { return }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                _ = await self?.client.handleAppForeground()
            }
        }
    }

    private func stopObservingForeground() {
        if let observer = foregroundObserver {
            NotificationCenter.default.removeObserver(observer)
            foregroundObserver = nil
        }
    }
}

// MARK: - UIKit Presentation Helper

@MainActor
public extension Albus {
    /// Presents the Albus messenger modally from a UIKit view controller.
    ///
    /// If an `AlbusMessengerViewController` is already presented by `presentingViewController`,
    /// updates its destination via the native bridge without reloading the WebView.
    @discardableResult
    static func present(
        _ options: AlbusPresentOptions = AlbusPresentOptions(),
        from presentingViewController: UIViewController,
        animated: Bool = true,
        completion: (() -> Void)? = nil
    ) -> AlbusMessengerViewController {
        if let existing = presentingViewController.presentedViewController as? AlbusMessengerViewController {
            shared.present(options)
            completion?()
            return existing
        }

        let controller = AlbusMessengerViewController(
            client: shared,
            initialOptions: options
        )
        controller.modalPresentationStyle = .pageSheet
        presentingViewController.present(controller, animated: animated, completion: completion)
        return controller
    }
}
#endif
