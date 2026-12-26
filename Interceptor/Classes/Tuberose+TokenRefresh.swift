import Foundation
import SwiftyLogger

/// Saved tokens could not be read, which is not the same as there being none.
struct TokenStorageUnreadable: LocalizedError {
    var errorDescription: String? {
        String(localized: "TOKEN_STORAGE_UNREADABLE")
    }
}

/// Starting and ending a refresh of the tokens, and how it went, for the screens.
extension Tuberose {
    /// The one way the app and the screens start a refresh. It replaces the one still running.
    @discardableResult
    func scheduleTokenRefresh() -> Task<Void, Never> {
        tokenRefreshTask?.cancel()
        let task = Task { [weak self] in
            guard !Task.isCancelled else { return }
            await self?.refreshTokens()
        }
        tokenRefreshTask = task
        return task
    }

    /// `scheduleTokenRefresh` for a tapped capture notification. It follows a refresh already running rather than replace
    /// it, because it refreshes nothing when its record is gone.
    @discardableResult
    func scheduleTokenRefresh(forTappedRecord recordID: String?) -> Task<Void, Never> {
        let running = tokenRefreshTask
        let task = Task { [weak self] in
            await withTaskCancellationHandler { await running?.value } onCancel: { running?.cancel() }
            guard !Task.isCancelled else { return }
            // A failure is kept in `tokenRefreshError`, which the token list shows.
            try? await self?.setToken(recordID: recordID)
        }
        tokenRefreshTask = task
        return task
    }

    /// Ends the scheduled refresh, including its wait for the history lock, without reporting a failure.
    @objc
    func cancelTokenRefresh() {
        tokenRefreshTask?.cancel()
        tokenRefreshTask = nil
    }

    /// Refreshes tokens after a capture notification is tapped.
    func setToken(recordID rawID: String?) async throws {
        try requireConsent()
        guard let rawID,
              let recordID = UUID(uuidString: rawID) else { return }
        let isRecorded: Bool
        do {
            isRecorded = try await historyStorage.withHistoryContainer { [historyLockURL] container, _ in
                try await detachedCancellable { try TokenRecordScanner.isRecorded(recordID, in: container, lockURL: historyLockURL) }
            }
        } catch {
            noteTokenRefreshFailure(error)
            throw error
        }
        guard isRecorded else { return }
        // A delayed notification must not overwrite a newer token with an older record.
        try await refreshTokensFromRecords()
    }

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
