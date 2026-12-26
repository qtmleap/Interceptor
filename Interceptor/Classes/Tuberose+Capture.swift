import Mudmouth
import NetworkExtension
import SwiftUI

/// Starting and stopping the tunnel: every control goes through here.
extension Tuberose {
    /// Once the VPN configuration is ready, right before the start, asks whether the consent given when the user asked
    /// still stands, and then `shouldStart`. Throws `CancellationError` when either says no.
    /// `generation` is the `consentGeneration` of that request, for a caller that waited before getting here.
    func startVPNTunnel(
        requestedIn generation: Int? = nil, shouldStart: (@MainActor @Sendable () -> Bool)? = nil,
    ) async throws {
        let expectedGeneration = generation ?? consentGeneration
        try requireConsent()
        guard store.loadError == nil else { throw CaptureHostList.HostError.unavailable }
        // Validate before Mudmouth generates the certificate.
        let targets = try CaptureHostList.enabledTargets(in: options)
        lastDisconnectError = nil
        // A declined start returns like a successful one, so the answer is noted on the way.
        var isCalledOff = false
        let decide: @MainActor @Sendable () -> Bool = {
            // Consent withdrawn and granted again since the request does not revive it.
            let isAllowed = self.consentGeneration == expectedGeneration && self.isConsentGranted && shouldStart?() != false
            isCalledOff = !isAllowed
            return isAllowed
        }
        if let connect {
            try await connect(decide)
        } else {
            try await mudmouth.startVPNTunnel(options: targets, shouldStart: decide)
        }
        guard !isCalledOff else { throw CancellationError() }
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
        // Taken before the stop, which a withdrawal may overlap.
        let generation = consentGeneration
        guard await reportingConnectionFailure(isStopping: true, { try await self.stopVPNTunnelAndWait() }) else { return }
        await reportingConnectionFailure { try await self.startVPNTunnel(requestedIn: generation) }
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
        let generation = consentGeneration
        let revocationStamp = pendingRevocations.recordStamp
        guard !reportingPendingRevocation() else { return }
        isUpdatingConnection = true
        defer { isUpdatingConnection = false }
        // Read again: at launch the observed status may not be loaded yet.
        let status = await vpn.current()
        guard !status.isCaptureRunning, status != .disconnecting,
              isAutoConnectAllowed(generation: generation, revocationStamp: revocationStamp) else { return }
        await reportingConnectionFailure {
            if let override {
                try await override()
            } else {
                // The start waits too, so it asks again at the last moment.
                try await self.startVPNTunnel {
                    self.isAutoConnectAllowed(generation: generation, revocationStamp: revocationStamp)
                }
            }
        }
    }

    /// Whether a start nobody asked for may still go ahead, compared with what was true before the first wait.
    private func isAutoConnectAllowed(generation: Int, revocationStamp: String?) -> Bool {
        generation == consentGeneration && activateOnForeground && isConsentGranted && !isStorageRecoveryActive()
            // Checked last, as it publishes why. One settled during the wait still calls it off.
            && !reportingPendingRevocation() && revocationStamp == pendingRevocations.recordStamp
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
