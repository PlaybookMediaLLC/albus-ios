import Albus
import SwiftUI
import UIKit
import UserNotifications

@main
struct AlbusExampleApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    @State private var showMessenger = false
    @State private var presentOptions: AlbusPresentOptions?
    @State private var unreadCount = 0
    @State private var statusText = "Anonymous session"
    @State private var unreadSubscription: AlbusSubscription?
    @State private var openSubscription: AlbusSubscription?
    @State private var closeSubscription: AlbusSubscription?

    var body: some Scene {
        WindowGroup {
            NavigationView {
                VStack(alignment: .leading, spacing: 16) {
                    Text("Albus iOS SDK Example")
                        .font(.title2.bold())

                    Text("Status: \(statusText)")
                        .font(.subheadline)
                        .foregroundColor(.secondary)

                    HStack {
                        Text("Unread replies:")
                            .font(.subheadline)
                        Text("\(unreadCount)")
                            .font(.subheadline.bold())
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(unreadCount > 0 ? Color.red : Color.secondary.opacity(0.2))
                            .foregroundColor(unreadCount > 0 ? .white : .primary)
                            .clipShape(Capsule())
                    }

                    Divider()

                    Button("Open Support Messenger") {
                        let options = AlbusPresentOptions(view: .messages)
                        presentOptions = options
                        Albus.present(options)
                        showMessenger = true
                    }
                    .buttonStyle(.borderedProminent)

                    Button("Enable APNs Push Notifications") {
                        requestPushPermissions()
                    }
                    .buttonStyle(.bordered)

                    Button("Identify Customer (Server-Signed JWT)") {
                        Task { await identifyCustomer() }
                    }
                    .buttonStyle(.bordered)

                    Button("Logout", role: .destructive) {
                        Task { await logoutCustomer() }
                    }
                    .buttonStyle(.bordered)

                    Spacer()
                }
                .padding(24)
                .navigationTitle("Albus Demo")
            }
            .sheet(isPresented: $showMessenger) {
                AlbusMessengerView(
                    options: presentOptions,
                    onDismiss: {
                        showMessenger = false
                        presentOptions = nil
                    }
                )
                .ignoresSafeArea()
            }
            .task {
                attachListeners()
                unreadCount = await Albus.getUnreadCount()
            }
            .onChange(of: scenePhase) { phase in
                if phase == .active {
                    Task {
                        unreadCount = await Albus.handleAppForeground()
                    }
                }
            }
        }
    }

    private func attachListeners() {
        appDelegate.onPushDeepLink = {
            showMessenger = true
        }
        unreadSubscription?.cancel()
        openSubscription?.cancel()
        closeSubscription?.cancel()

        unreadSubscription = Albus.onUnreadCountChange { count in
            unreadCount = count
        }
        openSubscription = Albus.on(.open) { event in
            if case .open(let options) = event {
                presentOptions = options
            }
            showMessenger = true
        }
        closeSubscription = Albus.on(.close) { _ in
            showMessenger = false
            presentOptions = nil
        }
    }

    private func requestPushPermissions() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) { granted, error in
            Task { @MainActor in
                if let error {
                    statusText = "Push permission error: \(error.localizedDescription)"
                    return
                }
                guard granted else {
                    statusText = "Push permission denied"
                    return
                }
                UIApplication.shared.registerForRemoteNotifications()
                statusText = "Requesting APNs device token..."
            }
        }
    }

    private func identifyCustomer() async {
        // SECURITY: Always fetch ssoToken from your own backend server.
        // Never embed your workspace widget secret in the iOS app.
        let ssoToken = ProcessInfo.processInfo.environment["ALBUS_DEMO_SSO_TOKEN"] ?? ""
        guard !ssoToken.isEmpty else {
            statusText = "Set ALBUS_DEMO_SSO_TOKEN from your backend to test identify()"
            return
        }

        let result = await Albus.identify(ssoToken: ssoToken)
        if result.success, let user = result.user {
            statusText = "Signed in as \(user.email)"
        } else {
            statusText = "Identify failed: \(result.error ?? "unknown error")"
        }
    }

    private func logoutCustomer() async {
        await Albus.logout()
        showMessenger = false
        unreadCount = 0
        statusText = "Logged out (push unregistered & session cleared)"
    }
}
