//
//  HistoryErasureMarker.swift
//  Interceptor
//
//  Remembers an erasure that did not complete.
//

import Foundation

/// What an erasure was asked to delete. `allSavedData` covers both others, neither of which covers the other.
enum ErasureScope: Int, Comparable {
    /// The plugin diagnostics alone.
    case diagnostics = 0
    /// The capture history and recent failures.
    case history = 1
    /// Those, the stored tokens and plugin diagnostics.
    case allSavedData

    static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    fileprivate var includesHistory: Bool {
        self != .diagnostics
    }

    fileprivate var includesDiagnostics: Bool {
        self != .history
    }
}

/// Set from before anything is erased until an erasure has completed, so that one cut short, also by the app being
/// killed, is still told of.
struct HistoryErasureMarker {
    private static let key = "HISTORY_ERASURE_INCOMPLETE"
    private static let diagnosticsKey = "DIAGNOSTICS_ERASURE_INCOMPLETE"

    var defaults: UserDefaults = .standard

    /// The widest erasure of the history that has not completed. Earlier versions stored `true`, which reads as the
    /// history.
    var scope: ErasureScope? {
        guard defaults.object(forKey: Self.key) != nil else { return nil }
        return ErasureScope(rawValue: defaults.integer(forKey: Self.key)) ?? .history
    }

    /// An erasure of the diagnostics alone has not completed. Kept apart from `scope`, so that the success of an erasure
    /// of the history does not speak for it.
    var isDiagnosticsSet: Bool {
        defaults.bool(forKey: Self.diagnosticsKey)
    }

    var isSet: Bool {
        scope != nil || isDiagnosticsSet
    }

    /// Never narrows what is already marked.
    func set(_ scope: ErasureScope) {
        guard scope.includesHistory else { return defaults.set(true, forKey: Self.diagnosticsKey) }
        defaults.set(max(scope, self.scope ?? scope).rawValue, forKey: Self.key)
    }

    /// Removes the mark of the history, or of all saved data.
    func clear() {
        defaults.removeObject(forKey: Self.key)
    }

    func clearDiagnostics() {
        defaults.removeObject(forKey: Self.diagnosticsKey)
    }
}

/// The erasures of this process, so that the success of one does not speak for another still running or failed since.
/// A mark goes once none that concerns it is running and one that covers it has succeeded, having begun after the latest
/// failure. The history and the diagnostics are counted apart.
@MainActor
final class HistoryErasureLedger {
    /// The app's, which the screens and storage recovery share.
    static let shared = HistoryErasureLedger(marker: HistoryErasureMarker())

    struct Erasure {
        fileprivate let scope: ErasureScope
        fileprivate let began: UInt64
    }

    /// The erasures that concern one mark.
    private struct Tally {
        var running = 0
        var latestFailure: UInt64 = 0
        /// The widest erasure that succeeded and still counts.
        var covered: ErasureScope?

        mutating func begin() {
            if running == 0 { covered = nil }
            running += 1
        }

        /// `failedAt` is when a failed one ended. Returns what now counts, once none is running.
        mutating func finish(_ erasure: Erasure, failedAt: UInt64?) -> ErasureScope? {
            running -= 1
            if let failedAt {
                latestFailure = failedAt
                covered = nil
            } else if erasure.began > latestFailure {
                covered = max(erasure.scope, covered ?? erasure.scope)
            }
            return running == 0 ? covered : nil
        }
    }

    let marker: HistoryErasureMarker
    private var history = Tally()
    private var diagnostics = Tally()
    /// Orders what begins against what fails.
    private var clock: UInt64 = 0

    init(marker: HistoryErasureMarker) {
        self.marker = marker
    }

    var isErasing: Bool {
        history.running > 0 || diagnostics.running > 0
    }

    /// Ahead of the first deletion, so that the marker is there should the app be killed during it.
    func begin(_ scope: ErasureScope) -> Erasure {
        if scope.includesHistory { history.begin() }
        if scope.includesDiagnostics { diagnostics.begin() }
        clock += 1
        marker.set(scope)
        return Erasure(scope: scope, began: clock)
    }

    func finish(_ erasure: Erasure, succeeded: Bool) {
        if !succeeded { clock += 1 }
        let failedAt = succeeded ? nil : clock
        if erasure.scope.includesHistory, let covered = history.finish(erasure, failedAt: failedAt),
           let marked = marker.scope, covered >= marked
        {
            marker.clear()
        }
        if erasure.scope.includesDiagnostics, diagnostics.finish(erasure, failedAt: failedAt) != nil {
            marker.clearDiagnostics()
        }
    }
}

extension Tuberose {
    var erasureMarker: HistoryErasureMarker {
        erasureLedger.marker
    }

    /// Once per launch and once after every erasure cut short, until one completes. Not while one is running, nor in
    /// place of a failure still waiting to be acknowledged, nor on top of the one that says the diagnostics remain.
    func reportIncompleteErasure() {
        guard erasureMarker.isSet, !erasureLedger.isErasing, !hasReportedIncompleteErasure, pendingDataErasure == nil
        else { return }
        let scope = erasureMarker.scope
        if scope == nil, pendingDiagnosticsErasure != nil || pendingWithdrawal != nil { return }
        hasReportedIncompleteErasure = true
        // All saved data includes the diagnostics, so its notice speaks for them too.
        var notices: [String] = []
        if scope == .allSavedData {
            notices.append(String(localized: "SAVED_DATA_ERASURE_INCOMPLETE"))
        } else {
            if scope != nil { notices.append(String(localized: "HISTORY_ERASURE_INCOMPLETE")) }
            if erasureMarker.isDiagnosticsSet { notices.append(String(localized: "DIAGNOSTICS_ERASURE_INCOMPLETE")) }
        }
        pendingDataErasureError = notices.joined(separator: "\n")
    }
}
