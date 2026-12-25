import Mudmouth

/// What a withdrawal could not finish. Consent itself is revoked either way.
struct ConsentWithdrawalResult {
    var captureStopError: (any Error)?
    var diagnosticsError: (any Error)?

    var isComplete: Bool {
        captureStopError == nil && diagnosticsError == nil
    }
}

extension Tuberose {
    /// The recovery screen's withdrawal. Consent is revoked before anything that can fail or wait, and the result
    /// reports what `withdrawCaptureConsent` cannot: whether a running tunnel really stopped.
    func withdrawCaptureConsentAndWait(cancelAutomation: @MainActor () -> Void) async -> ConsentWithdrawalResult {
        revokeCaptureConsent()
        // Plugin startup may have work in flight. Grants and pending revocations stay, so nothing is re-enabled.
        cancelAutomation()
        var result = ConsentWithdrawalResult()
        do { try diagnostics.clear() } catch { result.diagnosticsError = error }
        // A stop already running keeps the flag, and clears it when it is done.
        let ownsUpdate = !isUpdatingConnection
        if ownsUpdate { isUpdatingConnection = true }
        defer { if ownsUpdate { isUpdatingConnection = false } }
        // With nothing running there is nothing to wait for, and a failure to ask would be a false alarm.
        if await !vpn.current().isStopped {
            do { try await stopVPNTunnelAndWait() } catch { result.captureStopError = error }
        }
        return result
    }
}
