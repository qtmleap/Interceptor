import Combine
import Foundation
import os
import SwiftData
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
        do { try await clearAllHistory(in: context) } catch { failures.append((.history, error)) }
        do { try clearAllStoredTokens() } catch { failures.append((.tokens, error)) }
        do { try diagnostics.clear() } catch { failures.append((.diagnostics, error)) }
        if !failures.isEmpty { throw DataErasureFailure(failures: failures) }
    }

    /// Deletes the capture history only; stored tokens are kept. Batches already saved stay deleted if a later one fails.
    func clearAllHistory(in context: ModelContext? = nil) async throws {
        let container = try context?.container ?? historyContainer()
        let lockURL = historyLockURL
        // iOS kills an app suspended while it holds the lock, so deletion ends between batches when time runs out.
        let isExpired = OSAllocatedUnfairLock(initialState: false)
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "HistoryDeletion") {
            isExpired.withLock { $0 = true }
        }
        defer {
            if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
            // Also after a failure, which may have deleted a part.
            historyDidChange()
        }
        try await Task.detached(priority: .userInitiated) {
            try HistoryEraser.deleteAll(in: container, lockURL: lockURL, shouldStop: { isExpired.withLock { $0 } })
        }.value
        forgetProcessedRecords()
    }
}

/// What `clearAllCapturedData` could not delete.
struct DataErasureFailure: LocalizedError {
    enum Part: Equatable {
        case history, tokens, diagnostics

        var title: String {
            switch self {
                case .history: String(localized: "DATA_ERASURE_HISTORY")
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
