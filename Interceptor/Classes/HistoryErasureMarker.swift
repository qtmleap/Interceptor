//
//  HistoryErasureMarker.swift
//  Interceptor
//
//  Remembers an erasure of the history that did not complete.
//

import Foundation

/// Set from before the history is erased until an erasure has completed, so that one cut short, also by the app being
/// killed, is still told of.
struct HistoryErasureMarker {
    private static let key = "HISTORY_ERASURE_INCOMPLETE"

    var defaults: UserDefaults = .standard

    var isSet: Bool {
        defaults.bool(forKey: Self.key)
    }

    func set() {
        defaults.set(true, forKey: Self.key)
    }

    func clear() {
        defaults.removeObject(forKey: Self.key)
    }
}

extension Tuberose {
    /// Once per launch and once after every erasure cut short, until one completes. Not while one is running, nor in
    /// place of a failure still waiting to be acknowledged.
    func reportIncompleteErasure() {
        guard erasureMarker.isSet, runningHistoryErasures == 0, !hasReportedIncompleteErasure,
              pendingDataErasure == nil
        else { return }
        hasReportedIncompleteErasure = true
        pendingDataErasureError = String(localized: "HISTORY_ERASURE_INCOMPLETE")
    }
}
