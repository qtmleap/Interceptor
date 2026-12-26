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
            // Also returns when the refresh is ended because the app left the foreground.
            await (tuberose ?? .default).scheduleTokenRefresh(forTappedRecord: recordID).value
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
    @State private var storage = HistoryStorage.shared

    init() {
        appDelegate.tuberose = tuberose
    }

    var body: some Scene {
        WindowGroup {
            if let container = storage.container {
                ContentView()
                    .environmentObject(tuberose)
                    .environment(tuberose.mudmouth)
                    .environment(automation)
                    .environmentIsFirstLaunch()
                    .modelContainer(container)
            } else if storage.state == .opening {
                // The first open has not failed yet, so this is not the recovery screen's business.
                ProgressView()
            } else {
                StorageRecoveryView(storage: storage, cancelAutomation: { automation.cancelStartup() })
                    .environmentObject(tuberose)
                    .modelContainer(storage.fallback)
            }
        }
    }
}
