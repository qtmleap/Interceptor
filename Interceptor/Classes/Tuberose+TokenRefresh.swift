import SwiftyLogger

/// How a refresh of the tokens went, for the screens.
extension Tuberose {
    /// `refreshTokensFromRecords` for callers that have no one to tell: a failure stays in `tokenRefreshError`. Also
    /// retries one.
    func refreshTokens() async {
        do {
            try await refreshTokensFromRecords()
        } catch {
            SwiftyLogger.error("Failed to refresh tokens: \(error)")
        }
    }

    /// Keeps why a refresh failed. One that was not allowed to read, or was given up on, did not fail.
    func noteTokenRefreshFailure(_ error: any Error) {
        guard isConsentGranted else { return }
        switch error {
            // The recovery screen reports a closed history.
            case is CancellationError, is HistoryStorage.Unavailable: return
            default: tokenRefreshError = error.localizedDescription
        }
    }
}
