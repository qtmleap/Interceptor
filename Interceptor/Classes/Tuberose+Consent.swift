import Foundation
import Mudmouth

/// What a withdrawal could not finish. Consent itself is revoked either way.
struct ConsentWithdrawalResult {
    /// `nil` only when capture was confirmed stopped.
    var captureStopError: (any Error)?
    var diagnosticsError: (any Error)?

    var isComplete: Bool {
        captureStopError == nil && diagnosticsError == nil
    }

    var errorMessage: String? {
        let lines = [
            captureStopError.map { "\(String(localized: "CONSENT_WITHDRAW_STOP_UNCONFIRMED"))\n\($0.localizedDescription)" },
            diagnosticsError.map { "\(DataErasureFailure.Part.diagnostics.title): \($0.localizedDescription)" },
        ].compactMap(\.self)
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }
}

extension Tuberose {
    func requireConsent() throws {
        guard isConsentGranted else { throw CaptureAuthorization.Failure.consentRequired }
    }

    /// Granting consent again has to wait for these.
    var isConsentGrantBlocked: Bool {
        isDeletingSavedData || isWithdrawingConsent
    }

    /// The one withdrawal of every screen. Consent is revoked before anything that can fail or wait, and the result
    /// reports whether a running tunnel really stopped. A call during a withdrawal returns that one's result.
    @discardableResult
    func withdrawCaptureConsentAndWait(cancelAutomation: @MainActor () -> Void) async -> ConsentWithdrawalResult {
        revokeCaptureConsent()
        // Plugin startup may have work in flight. Grants and pending revocations stay, so nothing is re-enabled.
        cancelAutomation()
        if let withdrawal { return await withdrawal.value }
        isWithdrawingConsent = true
        let task = Task { await finishWithdrawal() }
        withdrawal = task
        return await task.value
    }

    private func finishWithdrawal() async -> ConsentWithdrawalResult {
        var result = ConsentWithdrawalResult()
        // A stop already running keeps the flag, and clears it when it is done.
        let ownsUpdate = !isUpdatingConnection
        if ownsUpdate { isUpdatingConnection = true }
        defer {
            if ownsUpdate { isUpdatingConnection = false }
            withdrawal = nil
            isWithdrawingConsent = false
        }
        // Collected after the stop, so that waiting for its lock never delays the stop.
        let erasure = Task { [diagnostics] in try await diagnostics.clearAsync() }
        // With nothing running there is nothing to wait for, and a failure to ask would be a false alarm.
        // A status that cannot be read is not "nothing running".
        if await !vpn.query().isStopped {
            do { try await stopVPNTunnelAndWait() } catch { result.captureStopError = error }
        }
        do { try await erasure.value } catch { result.diagnosticsError = error }
        if let message = result.errorMessage { pendingWithdrawalError = message }
        return result
    }
}
