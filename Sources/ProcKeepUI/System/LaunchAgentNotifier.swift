import AppKit
import Foundation
import ProcKeepCore
import UserNotifications

@MainActor
public final class LaunchAgentNotifier: NSObject, UNUserNotificationCenterDelegate {
    public static let shared = LaunchAgentNotifier()

    private var didConfigure = false
    private var authorizationRequested = false
    public var onOpenServices: (() -> Void)?

    private override init() {
        super.init()
    }

    private var canUseNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app"
            && Bundle.main.bundleIdentifier != nil
    }

    public func configureIfAvailable(onOpenServices: @escaping () -> Void) {
        self.onOpenServices = onOpenServices
        guard canUseNotifications, !didConfigure else { return }
        didConfigure = true
        UNUserNotificationCenter.current().delegate = self
    }

    public func notifyNewLaunchAgents(_ items: [UserLaunchAgentItem]) {
        guard !items.isEmpty, canUseNotifications else { return }
        let names = items.map(\.displayName).joined(separator: "、")
        let title = L("guard.notification.newTitle")
        let body = String(format: L("guard.notification.newBody"), names)
        deliver(identifier: "prockeep.new.\(items.map(\.label).joined(separator: ","))", title: title, body: body)
    }

    public func notifyAutoBlockedLaunchAgents(_ items: [UserLaunchAgentItem]) {
        guard !items.isEmpty, canUseNotifications else { return }
        let names = items.map(\.displayName).joined(separator: "、")
        let title = L("guard.notification.blockedTitle")
        let body = String(format: L("guard.notification.blockedBody"), names)
        deliver(identifier: "prockeep.blocked.\(UUID().uuidString)", title: title, body: body)
    }

    private nonisolated static func isAuthorizedToNotify() async -> Bool {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus == .authorized
            || settings.authorizationStatus == .provisional
    }

    private func deliver(identifier: String, title: String, body: String) {
        let shouldRequest = !authorizationRequested
        authorizationRequested = true
        Task { @MainActor in
            let center = UNUserNotificationCenter.current()
            if shouldRequest {
                let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
                guard granted else { return }
            } else {
                guard await Self.isAuthorizedToNotify() else {
                    return
                }
            }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            try? await center.add(request)
        }
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound])
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            LaunchAgentNotifier.shared.onOpenServices?()
        }
        completionHandler()
    }
}
