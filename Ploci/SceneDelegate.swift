import UIKit

final class SceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?

    func scene(_ scene: UIScene, openURLContexts contexts: Set<UIOpenURLContext>) {
        if let url = contexts.first?.url { AppDelegate.shared.openNote(url) }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        AppDelegate.shared.bridge?.notify("active")
    }

    func sceneWillResignActive(_ scene: UIScene) {
        AppDelegate.shared.bridge?.notify("inactive")
    }

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = ViewController()
        self.window = window
        window.makeKeyAndVisible()
        if let url = connectionOptions.urlContexts.first?.url { AppDelegate.shared.openNote(url) }
        if let response = connectionOptions.notificationResponse {
            AppDelegate.shared.receive(response)
        }
    }
}
