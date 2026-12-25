import Foundation
import NetworkExtension
import Observation

/// The one VPN state every screen reads, and the report of a tunnel that went down on its own.
extension Tuberose {
    var vpnStatus: NEVPNStatus {
        vpn.observed()
    }

    var isConnected: Bool {
        vpnStatus == .connected
    }

    /// What the capture switch shows.
    var isCaptureRunning: Bool {
        vpnStatus.isCaptureRunning
    }

    /// One rule for every start and stop control.
    var isCaptureControlDisabled: Bool {
        isUpdatingConnection || vpnStatus.isTransitioning
    }

    /// Surfaces why the tunnel went down, unless this app asked it to.
    func vpnStatusDidChange() async {
        let status = vpnStatus
        if status.isCaptureRunning {
            // Also covers a tunnel started from the system settings.
            isExpectingCapture = true
        } else if status.isStopped, isExpectingCapture {
            isExpectingCapture = false
            if let error = await vpn.lastDisconnectError() {
                lastDisconnectError = error.localizedDescription
            }
        }
    }

    func observeVPNStatus() {
        withObservationTracking {
            _ = vpnStatus
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.observeVPNStatus()
                await self.vpnStatusDidChange()
            }
        }
    }
}

enum CaptureControlError: LocalizedError {
    case stateChanging
    /// The VPN status could not be read, so the tunnel may still be running.
    case stopUnconfirmed

    var errorDescription: String? {
        switch self {
            case .stateChanging: String(localized: "CAPTURE_STATE_CHANGING")
            case .stopUnconfirmed: String(localized: "CAPTURE_STOP_UNCONFIRMED")
        }
    }
}
