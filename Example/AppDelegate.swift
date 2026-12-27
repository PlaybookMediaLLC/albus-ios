import Albus
import UIKit
import UserNotifications

/// Example `UIApplicationDelegate` and `UNUserNotificationCenterDelegate` showing full APNs setup.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    var onPushDeepLink: (@MainActor () -> Void)?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UNUserNotificationCenter.current().delegate = self

        let instanceUrl = ProcessInfo.processInfo.environment["ALBUS_INSTANCE_URL"]
            ?? "https://support.example.com"
        let workspace = ProcessInfo.processInfo.environment["ALBUS_WORKSPACE"]
            ?? "acme"

        do {
            try Albus.configure(
                AlbusConfiguration(
                    instanceUrl: instanceUrl,
                    workspace: workspace,
                    theme: .auto,
                    debug: true
                )
            )
        } catch {
            assertionFailure("Failed to configure Albus SDK: \(error.localizedDescription)")
        }

        return true
    }

    func application(
        _ application: UIApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        let appId = Bundle.main.bundleIdentifier ?? "com.acme.albusexample"
        #if DEBUG
        let environment: AlbusPushEnvironment = .sandbox
        #else
        let environment: AlbusPushEnvironment = .production
        #endif

        Task {
            do {
                let result = try await Albus.setPushToken(
                    deviceToken,
                    appId: appId,
                    environment: environment
                )
                print("Albus push registered=\(result.registered) configured=\(result.pushConfigured)")
            } catch {
                print("Albus push registration failed: \(error.localizedDescription)")
            }
        }
    }

    func application(
        _ application: UIApplication,
        didFailToRegisterForRemoteNotificationsWithError error: Error
    ) {
        print("APNs registration failed: \(error.localizedDescription)")
    }

    // MARK: - UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        guard let payload = AlbusPush.parse(notification.request.content.userInfo) else {
            return [.banner, .list, .sound, .badge]
        }
        let show = await MainActor.run { Albus.shouldShowForeground(payload) }
        return show ? [.banner, .list, .sound, .badge] : []
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let payload = AlbusPush.parse(response.notification.request.content.userInfo) else {
            return
        }
        let handled = await Albus.handlePush(payload)
        if handled {
            await MainActor.run {
                self.onPushDeepLink?()
            }
        }
    }
}
