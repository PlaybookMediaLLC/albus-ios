#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit

/// SwiftUI view embedding the hardened Albus in-app messenger inside sheets or navigation stacks.
public struct AlbusMessengerView: UIViewControllerRepresentable {
    public let client: AlbusClient
    public let options: AlbusPresentOptions?
    public let onOpenExternalURL: (@MainActor @Sendable (URL) -> Void)?
    public let onDismiss: (@MainActor @Sendable () -> Void)?

    public init(
        client: AlbusClient = Albus.shared,
        options: AlbusPresentOptions? = nil,
        onOpenExternalURL: (@MainActor @Sendable (URL) -> Void)? = nil,
        onDismiss: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.client = client
        self.options = options
        self.onOpenExternalURL = onOpenExternalURL
        self.onDismiss = onDismiss
    }

    public final class Coordinator {
        var lastAppliedOptions: AlbusPresentOptions?
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public func makeUIViewController(context: Context) -> AlbusMessengerViewController {
        context.coordinator.lastAppliedOptions = options
        return AlbusMessengerViewController(
            client: client,
            initialOptions: options,
            onOpenExternalURL: onOpenExternalURL,
            onDismiss: onDismiss
        )
    }

    public func updateUIViewController(
        _ uiViewController: AlbusMessengerViewController,
        context: Context
    ) {
        guard let options, options != context.coordinator.lastAppliedOptions else {
            return
        }
        context.coordinator.lastAppliedOptions = options
        client.present(options)
    }

    public static func dismantleUIViewController(
        _ uiViewController: AlbusMessengerViewController,
        coordinator: Coordinator
    ) {
        uiViewController.detachAndCleanup()
    }
}
#endif
