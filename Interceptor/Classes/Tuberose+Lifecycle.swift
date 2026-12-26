import Foundation
import UIKit

/// What returning to the app and leaving it start and call off.
extension Tuberose {
    @objc
    func didBecomeActiveNotification() {
        isForegroundActive = true
        foregroundSession += 1
        let previous = autoConnectTask
        previous?.cancel()
        reportIncompleteErasure()
        guard isConsentGranted else { return }
        // Capture remains useful when notification permission is denied or no notification is tapped.
        scheduleTokenRefresh()
        let session = foregroundSession
        autoConnectTask = Task { [weak self] in
            // The one cancelled above may still hold the controls while it ends.
            await previous?.value
            guard !Task.isCancelled else { return }
            await self?.autoConnect(requestedIn: session)
        }
    }

    /// Unlike Control Center or an alert, this is leaving the app, so the next return may connect again.
    @objc
    func didEnterBackgroundNotification() {
        isForegroundActive = false
        foregroundSession += 1
        autoConnectTask?.cancel()
        setAutoConnectSuppressed(false)
    }
}
