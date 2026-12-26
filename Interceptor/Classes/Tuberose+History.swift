import Combine
import Foundation
import Mudmouth
import os
import SwiftData
import SwiftyLogger
import UIKit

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

    /// Deletes the capture history, all stored tokens and plugin diagnostics. Each is attempted even when another fails.
    func clearAllCapturedData(in context: ModelContext? = nil) async throws {
        var failures: [DataErasureFailure.Failure] = []
        do {
            try await clearAllHistory(in: context)
        } catch let error as DataErasureFailure {
            failures += error.failures
        } catch {
            failures.append((.history, error))
        }
        do { try await clearAllStoredTokens() } catch { failures.append((.tokens, error)) }
        do { try await diagnostics.clearAsync() } catch { failures.append((.diagnostics, error)) }
        if !failures.isEmpty { throw DataErasureFailure(failures: failures) }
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
            try await diagnostics.clearAsync(timeout: timeout)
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
        // First, so they go even when the history cannot be deleted. Neither failing keeps the other from being tried.
        var failureLogError: (any Error)?
        do { try await captureFailures.clearAsync() } catch { failureLogError = error }
        do {
            try await deleteHistory(in: context)
        } catch {
            guard let failureLogError else { throw error }
            throw DataErasureFailure(failures: [(.failureLog, failureLogError), (.history, error)])
        }
        if let failureLogError { throw DataErasureFailure(failures: [(.failureLog, failureLogError)]) }
    }

    private func deleteHistory(in context: ModelContext?) async throws {
        // Held until the deletion ends, so that a reset never removes the files under it.
        try await historyStorage.withHistoryContainer { container, _ in
            try await deleteHistory(from: context?.container ?? container)
        }
    }

    private func deleteHistory(from container: ModelContainer) async throws {
        let (lockURL, lockTimeout, epochURL) = (historyLockURL, historyLockTimeout, historyEpochURL)
        // iOS kills an app suspended while it holds the lock, so deletion ends between batches when time runs out.
        let isExpired = OSAllocatedUnfairLock(initialState: false)
        let backgroundTask = BackgroundTaskHandle(backgroundTasks, name: "HistoryDeletion") {
            isExpired.withLock { $0 = true }
        }
        defer {
            backgroundTask.endOnce()
            // Also after a failure, which may have deleted a part.
            historyDidChange()
        }
        try await Task.detached(priority: .userInitiated) {
            try HistoryEraser.deleteAll(
                in: container, lockURL: lockURL, lockTimeout: lockTimeout, epochURL: epochURL,
                shouldStop: { isExpired.withLock { $0 } },
            )
        }.value
        forgetProcessedRecords()
    }
}

/// UIKit's background time; tests replace it.
struct BackgroundTaskSource {
    var begin: @MainActor (_ name: String, _ expiration: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    var end: @MainActor (UIBackgroundTaskIdentifier) -> Void

    static let live = BackgroundTaskSource(
        begin: { UIApplication.shared.beginBackgroundTask(withName: $0, expirationHandler: $1) },
        end: { UIApplication.shared.endBackgroundTask($0) },
    )
}

/// A background task that is ended exactly once: inside its expiration handler, as UIKit requires, or when the work
/// is done, whichever comes first.
@MainActor
final class BackgroundTaskHandle {
    private let source: BackgroundTaskSource
    private var identifier = UIBackgroundTaskIdentifier.invalid
    private var isEndRequested = false

    init(_ source: BackgroundTaskSource, name: String, onExpiration: @escaping @MainActor @Sendable () -> Void) {
        self.source = source
        identifier = source.begin(name) { [weak self] in
            onExpiration()
            self?.endOnce()
        }
        // It may have expired before the identifier was known.
        if isEndRequested { endOnce() }
    }

    func endOnce() {
        isEndRequested = true
        guard identifier != .invalid else { return }
        source.end(identifier)
        identifier = .invalid
    }
}

/// The exchanges that never completed, which the tunnel keeps beside the history; tests replace it.
struct CaptureFailureSource: Sendable {
    /// Throws when they cannot be read, which is not the same as there being none.
    var recent: @Sendable () throws -> [CaptureFailure]
    /// Blocks while the tunnel holds the lock of the failures, so it is run through `clearAsync`.
    var clear: @Sendable () throws -> Void

    static let live = CaptureFailureSource(
        recent: { try ProxyRecorder.loadRecentFailures() },
        clear: { try ProxyRecorder.clearRecentFailures() },
    )

    /// `clear` away from the caller's actor. Mudmouth gives up on a lock that stays taken.
    func clearAsync() async throws {
        try await Task.detached(priority: .userInitiated) { [clear] in try clear() }.value
    }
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
