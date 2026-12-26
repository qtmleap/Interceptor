//
//  HistoryErasureMarker.swift
//  Interceptor
//
//  Remembers an erasure that did not complete.
//

import Foundation

/// What an erasure was asked to delete. A wider one covers a narrower one.
enum ErasureScope: Int, Comparable {
    /// The capture history and recent failures.
    case history = 1
    /// Those, the stored tokens and plugin diagnostics.
    case allSavedData

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// Set from before anything is erased until an erasure has completed, so that one cut short, also by the app being
/// killed, is still told of.
struct HistoryErasureMarker {
    private static let key = "HISTORY_ERASURE_INCOMPLETE"

    var defaults: UserDefaults = .standard

    /// The widest erasure that has not completed. Earlier versions stored `true`, which reads as the history.
    var scope: ErasureScope? {
        guard defaults.object(forKey: Self.key) != nil else { return nil }
        return ErasureScope(rawValue: defaults.integer(forKey: Self.key)) ?? .history
    }

    var isSet: Bool {
        scope != nil
    }

    /// Never narrows what is already marked.
    func set(_ scope: ErasureScope) {
        defaults.set(max(scope, self.scope ?? scope).rawValue, forKey: Self.key)
    }

    func clear() {
        defaults.removeObject(forKey: Self.key)
    }
}

/// The erasures of this process, so that the success of one does not speak for another still running or failed since.
/// The marker goes once none is running and one that covers it has succeeded, having begun after the latest failure.
@MainActor
final class HistoryErasureLedger {
    /// The app's, which the screens and storage recovery share.
    static let shared = HistoryErasureLedger(marker: HistoryErasureMarker())

    struct Erasure {
        fileprivate let scope: ErasureScope
        fileprivate let began: UInt64
    }

    let marker: HistoryErasureMarker
    private var running = 0
    /// Orders what begins against what fails.
    private var clock: UInt64 = 0
    private var latestFailure: UInt64 = 0
    /// The widest erasure that succeeded and still counts.
    private var covered: ErasureScope?

    init(marker: HistoryErasureMarker) {
        self.marker = marker
    }

    var isErasing: Bool {
        running > 0
    }

    /// Ahead of the first deletion, so that the marker is there should the app be killed during it.
    func begin(_ scope: ErasureScope) -> Erasure {
        if running == 0 { covered = nil }
        running += 1
        clock += 1
        marker.set(scope)
        return Erasure(scope: scope, began: clock)
    }

    func finish(_ erasure: Erasure, succeeded: Bool) {
        running -= 1
        if !succeeded {
            clock += 1
            latestFailure = clock
            covered = nil
        } else if erasure.began > latestFailure {
            covered = max(erasure.scope, covered ?? erasure.scope)
        }
        if running == 0, let covered, let marked = marker.scope, covered >= marked { marker.clear() }
    }
}

extension Tuberose {
    var erasureMarker: HistoryErasureMarker {
        erasureLedger.marker
    }

    /// Once per launch and once after every erasure cut short, until one completes. Not while one is running, nor in
    /// place of a failure still waiting to be acknowledged.
    func reportIncompleteErasure() {
        guard let scope = erasureMarker.scope, !erasureLedger.isErasing, !hasReportedIncompleteErasure,
              pendingDataErasure == nil
        else { return }
        hasReportedIncompleteErasure = true
        pendingDataErasureError = switch scope {
            case .history: String(localized: "HISTORY_ERASURE_INCOMPLETE")
            case .allSavedData: String(localized: "SAVED_DATA_ERASURE_INCOMPLETE")
        }
    }
}
