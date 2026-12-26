import Mudmouth
import NetworkExtension
import SwiftUI

/// Starting and stopping the tunnel: every control goes through here.
extension Tuberose {
    func startVPNTunnel() async throws {
        try requireConsent()
        guard store.loadError == nil else { throw CaptureHostList.HostError.unavailable }
        // Validate before Mudmouth generates the certificate.
        let targets = try CaptureHostList.enabledTargets(in: options)
        lastDisconnectError = nil
        if let connect {
            try await connect()
        } else {
            try await mudmouth.startVPNTunnel(options: targets)
        }
        isExpectingCapture = true
        lastConnectionError = nil
    }

    /// Only requests the stop, for callers that cannot wait or report.
    func stopVPNTunnel() {
        isExpectingCapture = false
        if let disconnect {
            disconnect()
        } else {
            mudmouth.stopVPNTunnel()
        }
    }

    /// Stops the tunnel and returns only once it is down.
    func stopVPNTunnelAndWait() async throws {
        isExpectingCapture = false
        do {
            if let requestStop {
                try await requestStop()
            } else if let disconnect {
                disconnect()
            } else {
                try await mudmouth.stopVPNTunnelThrowing()
            }
            var last = VPNStatusQueryResult.unavailable
            let isStopped = await stopWaiter.wait {
                last = await vpn.query()
                return last.isStopped
            }
            guard isStopped else {
                throw last == .unavailable ? CaptureControlError.stopUnconfirmed : CaptureControlError.stateChanging
            }
        } catch {
            // Still up, so a later drop is worth reporting again.
            isExpectingCapture = vpnStatus.isCaptureRunning
            throw error
        }
    }

    /// The one entry point of the start and stop controls, so they are all disabled while either is working.
    func updateCapture(enabled: Bool) async throws {
        guard !isCaptureControlDisabled else { return }
        isUpdatingConnection = true
        defer { isUpdatingConnection = false }
        guard !enabled else { return try await startVPNTunnel() }
        do {
            try await stopVPNTunnelAndWait()
            lastConnectionError = nil
        } catch {
            reportConnectionFailure(error, isStopping: true)
            throw error
        }
    }

    /// The start used by the setup flow: reports instead of silently doing nothing while the state is changing.
    func startCapture() async throws {
        if isConnected { return }
        guard !isCaptureControlDisabled else { throw CaptureControlError.stateChanging }
        try await updateCapture(enabled: true)
    }

    /// Stops the running tunnel and starts it again, so it reopens the shared store.
    func restartCapture() async {
        guard !isCaptureControlDisabled else { return }
        isUpdatingConnection = true
        defer { isUpdatingConnection = false }
        guard await reportingConnectionFailure(isStopping: true, { try await self.stopVPNTunnelAndWait() }) else { return }
        await reportingConnectionFailure { try await self.startVPNTunnel() }
    }

    /// The recovery screen's stop. It also works while the tunnel is still connecting, which other controls wait out.
    func stopCaptureDuringRecovery() async {
        guard !isUpdatingConnection else { return }
        isUpdatingConnection = true
        defer { isUpdatingConnection = false }
        await reportingConnectionFailure(isStopping: true) { try await self.stopVPNTunnelAndWait() }
    }

    /// `updateCapture` with the failure published instead of thrown.
    func setCapture(enabled: Bool) async {
        await reportingConnectionFailure(isStopping: !enabled) { try await self.updateCapture(enabled: enabled) }
    }

    /// Starts capture on foreground when the user asked for it. `connect` exists for tests.
    func autoConnect(connect override: (@MainActor () async throws -> Void)? = nil) async {
        // Nothing may write to a history that is being recovered.
        guard activateOnForeground, isConsentGranted, !isUpdatingConnection, !isStorageRecoveryActive() else { return }
        // Taken before the wait below, to notice a withdrawal or a revocation made during it.
        let generation = autoConnectGeneration
        let revocationStamp = pendingRevocations.recordStamp
        guard !reportingPendingRevocation() else { return }
        isUpdatingConnection = true
        defer { isUpdatingConnection = false }
        // Read again: at launch the observed status may not be loaded yet.
        let status = await vpn.current()
        guard generation == autoConnectGeneration, activateOnForeground, isConsentGranted,
              !isStorageRecoveryActive(), !status.isCaptureRunning, status != .disconnecting,
              // Checked last and right before the start. One settled during the wait still calls it off.
              !reportingPendingRevocation(), revocationStamp == pendingRevocations.recordStamp else { return }
        await reportingConnectionFailure {
            if let override {
                try await override()
            } else {
                try await self.startVPNTunnel()
            }
        }
    }

    /// A plugin the user revoked may still hold its grant, so nothing reconnects on its own.
    private func reportingPendingRevocation() -> Bool {
        guard pendingRevocations.hasPending else { return false }
        lastConnectionError = String(localized: "AUTO_CONNECT_REVOCATION_PENDING")
        return true
    }

    /// `false` when the operation did not succeed.
    @discardableResult
    private func reportingConnectionFailure(isStopping: Bool = false, _ operation: () async throws -> Void) async -> Bool {
        do {
            try await operation()
            lastConnectionError = nil
            return true
        } catch is CancellationError {
            // A newer request superseded this one.
        } catch {
            reportConnectionFailure(error, isStopping: isStopping)
        }
        return false
    }

    private func reportConnectionFailure(_ error: any Error, isStopping: Bool) {
        lastConnectionError = error.localizedDescription
        // Set after the message, which resets it.
        connectionErrorKind = isStopping ? .stop : ConnectionErrorKind(startFailure: error)
    }
}

/// What `lastConnectionError` is about, so the alert can say so and offer a remedy.
enum ConnectionErrorKind: Equatable {
    case start
    /// The certificate or the VPN configuration is missing, which the setup flow can fix.
    case startNeedsSetup
    case stop

    init(startFailure error: any Error) {
        // Mudmouth reports a missing VPN configuration as code 1 of its own domain.
        let bridged = error as NSError
        let isNotSetUp = bridged.domain == "Mudmouth" && bridged.code == 1
        self = isNotSetUp || error as? MudmouthError == .certificateNotTrusted ? .startNeedsSetup : .start
    }

    var title: LocalizedStringKey {
        self == .stop ? "Unable to Stop Capture" : "Unable to Start Capture"
    }
}
