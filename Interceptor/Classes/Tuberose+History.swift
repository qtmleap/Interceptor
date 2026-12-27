import Combine
import Foundation
import Mudmouth
import SwiftData
import SwiftyLogger

/// Erasing captured data, and following what the tunnel writes to the history.
extension Tuberose {
    /// Refreshes open screens when the tunnel writes. A busy tunnel reloads them at most once per second.
    func observeHistoryChanges() {
        HistoryChangeRelay.start()
        historyObservation = NotificationCenter.default.publisher(for: HistoryChangeRelay.didChange)
            .receive(on: DispatchQueue.main)
            .throttle(for: .seconds(1), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.historyDidChange() }
            }
    }

    /// Deletes all stored tokens, the recent failures, the capture history and plugin diagnostics, in that order: the
    /// tokens are the most sensitive and need no lock. Each is attempted even when another fails.
    func clearAllCapturedData(in context: ModelContext? = nil) async throws {
        try await erasing(.allSavedData) { session in
            var failures: [DataErasureFailure.Failure] = []
            // Nothing may go for the history lock outside `session`. Records left over are listed by the next refresh.
            do { try await clearAllStoredTokens(listingExcludedRecords: false) } catch { failures.append((.tokens, error)) }
            let deletionDates = (try? tokenLedger.snapshot().deletionDates) ?? tokenLedger.notedDeletionDates
            let historyFailures = await eraseHistory(in: context, session: session)
            failures += historyFailures
            if !historyFailures.contains(where: { $0.part == .history }) { await noteNoRecordsLeft(of: deletionDates) }
            do { try await eraseDiagnostics(session: session) } catch { failures.append((.diagnostics, error)) }
            if !failures.isEmpty { throw DataErasureFailure(failures: failures) }
        }
    }

    /// `clearAllCapturedData` for the screens: one at a time, with the failure kept until acknowledged.
    /// `true` when everything was deleted; `false` also when a deletion was already running.
    @discardableResult
    func deleteSavedData(in context: ModelContext? = nil) async -> Bool {
        guard !isDeletingSavedData else { return false }
        isDeletingSavedData = true
        defer { isDeletingSavedData = false }
        do {
            try await clearAllCapturedData(in: context)
            return true
        } catch {
            pendingDataErasureError = error.localizedDescription
            return false
        }
    }

    /// `clearAllHistory` for the screens, with the failure kept until acknowledged.
    func deleteHistoryReportingFailure(in context: ModelContext? = nil) async {
        do {
            try await clearAllHistory(in: context)
        } catch {
            SwiftyLogger.error("Failed to delete records: \(error)")
            pendingDataErasureError = error.localizedDescription
        }
    }

    /// Deletes the saved tokens only, one request at a time, with the failure kept until acknowledged.
    /// `true` when they were deleted; `false` also when a deletion was already running.
    @discardableResult
    func deleteStoredTokens() async -> Bool {
        guard !isDeletingStoredTokens else { return false }
        isDeletingStoredTokens = true
        defer { isDeletingStoredTokens = false }
        do {
            try await clearAllStoredTokens()
            return true
        } catch {
            let message = "\(DataErasureFailure.Part.tokens.title): \(error.localizedDescription)"
            pendingTokenErasures.append(PendingError(source: .tokenErasure, message: message))
            return false
        }
    }

    /// `deleteToken` for the screens: one request per host at a time, with the failure kept until acknowledged, since the
    /// screen that asked may be gone by then. `true` when it was deleted; `false` also when a deletion was already running.
    @discardableResult
    func deleteStoredToken(forHost host: String) async -> Bool {
        guard deletingTokenHosts.insert(host).inserted else { return false }
        defer { deletingTokenHosts.remove(host) }
        do {
            try await deleteToken(forHost: host)
            return true
        } catch {
            let message = "\(DataErasureFailure.Part.tokens.title) (\(host)): \(error.localizedDescription)"
            pendingTokenErasures.append(PendingError(source: .tokenErasure, message: message))
            return false
        }
    }

    /// Deletes the plugin diagnostics only, one request at a time, with the failure kept until acknowledged.
    /// `true` when they were deleted; `false` also when a deletion was already running.
    @discardableResult
    func deletePluginDiagnostics(timeout: TimeInterval = PluginExecutionDiagnosticsStore.defaultLockTimeout) async -> Bool {
        guard !isDeletingPluginDiagnostics else { return false }
        isDeletingPluginDiagnostics = true
        defer { isDeletingPluginDiagnostics = false }
        do {
            try await eraseDiagnostics(timeout: timeout)
            return true
        } catch {
            let message = "\(DataErasureFailure.Part.diagnostics.title): \(error.localizedDescription)"
            pendingDiagnosticsErasure = PendingError(source: .diagnosticsErasure, message: message)
            return false
        }
    }

    /// Deletes the capture history and recent failures only; stored tokens are kept. Batches already saved stay deleted
    /// if a later one fails.
    func clearAllHistory(in context: ModelContext? = nil) async throws {
        try await erasing(.history) { session in
            let failures = await eraseHistory(in: context, session: session)
            guard let last = failures.last else { return }
            // Alone, or when time ran out for both, the error says it all without naming what it was.
            if last.part == .history, failures.count == 1 || failures.allSatisfy({ $0.error is HistoryEraser.Interrupted }) {
                throw last.error
            }
            throw DataErasureFailure(failures: failures)
        }
    }

    /// Erases the plugin diagnostics as a part of the erasure `session` belongs to, or else as an erasure of its own,
    /// with its own background time and mark. The wait for their lock ends when that time runs out.
    func eraseDiagnostics(
        session: ErasureSession? = nil, timeout: TimeInterval = PluginExecutionDiagnosticsStore.defaultLockTimeout,
    ) async throws {
        guard let session else {
            return try await erasing(.diagnostics) { try await eraseDiagnostics(session: $0, timeout: timeout) }
        }
        try await diagnostics.clearAsync(
            timeout: timeout, shouldCancel: { session.isOutOfTime }, step: { try session.step($0) },
        )
    }

    /// Runs one erasure under its own background time, marked as incomplete until `body` returns.
    private func erasing(_ scope: ErasureScope, _ body: (ErasureSession) async throws -> Void) async throws {
        let session = ErasureSession(backgroundTasks)
        let erasure = erasureLedger.begin(scope)
        defer { session.end() }
        do {
            try await body(session)
        } catch {
            erasureLedger.finish(erasure, succeeded: false)
            hasReportedIncompleteErasure = false
            throw error
        }
        erasureLedger.finish(erasure, succeeded: true)
    }

    /// The recent failures and then the history. Neither failing keeps the other from being tried.
    private func eraseHistory(in context: ModelContext?, session: ErasureSession) async -> [DataErasureFailure.Failure] {
        var failures: [DataErasureFailure.Failure] = []
        // First, so they go even when the history cannot be deleted.
        do { try await session.run(captureFailures.clear) } catch { failures.append((.failureLog, error)) }
        do {
            // Held until the deletion ends, so that a reset never removes the files under it.
            try await historyStorage.withHistoryContainer { container, _ in
                try await deleteHistory(from: context?.container ?? container, session: session)
            }
        } catch {
            failures.append((.history, error))
        }
        return failures
    }

    private func deleteHistory(from container: ModelContainer, session: ErasureSession) async throws {
        let (lockURL, lockTimeout, epochURL, save) = (historyLockURL, historyLockTimeout, historyEpochURL, historySave)
        // Also after a failure, which may have deleted a part.
        defer { historyDidChange() }
        // iOS kills an app suspended while it holds the lock, so deletion ends between batches when time runs out.
        try await Task.detached(priority: .userInitiated) {
            try HistoryEraser.deleteAll(
                in: container, lockURL: lockURL, lockTimeout: lockTimeout, epochURL: epochURL, save: save,
                shouldStop: { session.steps.isExpired }, steps: session.steps, remainingTime: { session.remainingTime },
            )
        }.value
        forgetProcessedRecords()
    }
}

/// The exchanges that never completed, which the tunnel keeps beside the history; tests replace it.
struct CaptureFailureSource: Sendable {
    /// Throws when they cannot be read, which is not the same as there being none.
    var recent: @Sendable () throws -> [CaptureFailure]
    /// Blocks while the tunnel holds the lock of the failures, so it is run through `ErasureSession.run`.
    var clear: ErasureSession.CancellableWork

    static let live = CaptureFailureSource(
        recent: { try ProxyRecorder.loadRecentFailures() },
        clear: { try ProxyRecorder.clearRecentFailures(shouldCancel: $0) },
    )
}

/// What `clearAllCapturedData` could not delete.
struct DataErasureFailure: LocalizedError {
    enum Part: Equatable {
        case history, failureLog, tokens, diagnostics

        var title: String {
            switch self {
                case .history: String(localized: "DATA_ERASURE_HISTORY")
                case .failureLog: String(localized: "DATA_ERASURE_FAILURE_LOG")
                case .tokens: String(localized: "DATA_ERASURE_TOKENS")
                case .diagnostics: String(localized: "DATA_ERASURE_DIAGNOSTICS")
            }
        }
    }

    typealias Failure = (part: Part, error: any Error)

    let failures: [Failure]

    var errorDescription: String? {
        let lines = failures.map { "\($0.part.title): \($0.error.localizedDescription)" }
        return ([String(localized: "DATA_ERASURE_PARTIAL")] + lines).joined(separator: "\n")
    }
}
