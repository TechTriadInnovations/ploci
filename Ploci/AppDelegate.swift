import UIKit
import UserNotifications

@main
final class AppDelegate: UIResponder, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    static var shared: AppDelegate { UIApplication.shared.delegate as! AppDelegate }
    weak var bridge: PlociBridge?
    private var token: String?
    private var pending: [String: String]?
    private var lastResponse: String?
    private var registering = false

    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    // 分发时签名可能改变，优先采用实际描述文件的环境。
    private lazy var environment: String = {
        if let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
           let data = try? Data(contentsOf: url),
           let start = data.range(of: Data("<?xml".utf8)),
           let end = data.range(of: Data("</plist>".utf8)), start.lowerBound < end.upperBound,
           let profile = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
           let rights = profile["Entitlements"] as? [String: Any],
           let name = rights["aps-environment"] as? String {
            return name == "development" ? "sandbox" : "production"
        }
        #if targetEnvironment(simulator)
        return "sandbox"
        #else
        return "production"
        #endif
    }()

    func state(request: Bool, completion: @escaping ([String: Any]) -> Void) {
        let center = UNUserNotificationCenter.current()
        if request {
            center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
                DispatchQueue.main.async { self.state(request: false, completion: completion) }
            }
            return
        }
        center.getNotificationSettings { settings in
            DispatchQueue.main.async {
                let status: String
                switch settings.authorizationStatus {
                case .authorized, .ephemeral: status = "authorized"
                case .provisional: status = "provisional"
                case .denied: status = "denied"
                default: status = "notDetermined"
                }
                if status == "authorized" || status == "provisional" {
                    if self.token == nil && !self.registering {
                        self.registering = true
                        UIApplication.shared.registerForRemoteNotifications()
                    }
                } else {
                    self.token = nil
                }
                var result: [String: Any] = ["permissionStatus": status, "environment": self.environment,
                    "active": UIApplication.shared.applicationState == .active]
                result["deviceToken"] = self.token
                result["tap"] = self.pending
                completion(result)
            }
        }
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        registering = false
        token = deviceToken.map { String(format: "%02x", $0) }.joined()
        bridge?.notify("changed")
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        registering = false
        token = nil
        bridge?.notify("failed")
    }

    func openNote(_ url: URL) {
        guard url.scheme == "ploci", url.host == "notes", url.pathComponents.count == 2,
              let id = UUID(uuidString: url.lastPathComponent) else { return }
        pending = ["id": UUID().uuidString, "type": "note.shared", "targetId": id.uuidString.lowercased()]
        bridge?.notify("changed")
    }

    func receive(_ response: UNNotificationResponse) {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let request = response.notification.request
        let info = request.content.userInfo
        guard let type = info["type"] as? String, request.identifier != lastResponse else { return }
        lastResponse = request.identifier
        pending = ["id": request.identifier, "type": type, "targetId": info["targetId"] as? String ?? ""]
        bridge?.notify("changed")
    }

    func consume(_ id: String) {
        if pending?["id"] == id { pending = nil }
    }

    func clear() {
        pending = nil
        UIApplication.shared.applicationIconBadgeNumber = 0
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        DispatchQueue.main.async {
            self.receive(response)
            completionHandler()
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        DispatchQueue.main.async {
            self.bridge?.notify("received")
            // 前台聊天由应用内横幅展示，避免与系统横幅重复。
            let type = notification.request.content.userInfo["type"] as? String
            let chat = type == "message.created" || type == "group.message.created"
            completionHandler(chat ? [.badge] : [.banner, .sound, .badge])
        }
    }
}
