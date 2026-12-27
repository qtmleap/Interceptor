import Foundation
import Mudmouth

/// Turns the tunnel's Darwin notification into one on this process's notification center. It is registered once for
/// the process and never removed, so no observer pointer can outlive its owner.
enum HistoryChangeRelay {
    static let didChange = Notification.Name("InterceptorHistoryDidChange")

    private static let registration: Void = CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(), nil,
        { _, _, _, _, _ in NotificationCenter.default.post(name: HistoryChangeRelay.didChange, object: nil) },
        ProxyRecorder.historyDidChangeNotification as CFString, nil, .deliverImmediately,
    )

    static func start() {
        _ = registration
    }
}
