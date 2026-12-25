import Mudmouth
import SwiftData
import SwiftUI
import UserNotifications

class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    weak var tuberose: Tuberose?
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void,
    ) {
        let recordID = response.notification.request.content.userInfo["recordID"] as? String
        // Safe: only called once, from the main actor task below.
        nonisolated(unsafe) let completionHandler = completionHandler
        Task { @MainActor in
            // A cold-launch tap can arrive before any view appears, so never depend on the injected reference.
            try? (tuberose ?? .default).setToken(recordID: recordID)
            completionHandler()
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler(CaptureAuthorization.isGranted ? [.banner, .sound] : [])
    }
}

@main
struct Interceptor: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    private let tuberose = Tuberose.default
    @State private var automation = AutomationController.live()

    init() {
        appDelegate.tuberose = tuberose
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(tuberose)
                .environment(tuberose.mudmouth)
                .environment(automation)
                .environmentIsFirstLaunch()
                .modelContainer(ModelContainer.default)
                .task { await automation.start() }
        }
    }
}
