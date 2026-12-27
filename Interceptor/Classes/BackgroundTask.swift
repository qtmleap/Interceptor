//
//  BackgroundTask.swift
//  Interceptor
//
//  UIKit's background time, and the steps that have to be over before it is given back.
//

import Foundation
import UIKit

/// UIKit's background time; tests replace it.
struct BackgroundTaskSource {
    var begin: @MainActor (_ name: String, _ expiration: @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    var end: @MainActor (UIBackgroundTaskIdentifier) -> Void
    /// Seconds left, without bound while the app is not in the background.
    var remainingTime: @MainActor () -> TimeInterval = { .greatestFiniteMagnitude }

    static let live = BackgroundTaskSource(
        begin: { UIApplication.shared.beginBackgroundTask(withName: $0, expirationHandler: $1) },
        end: { UIApplication.shared.endBackgroundTask($0) },
        remainingTime: {
            guard UIApplication.shared.applicationState == .background else { return .greatestFiniteMagnitude }
            return UIApplication.shared.backgroundTimeRemaining
        },
    )
}

/// A background task that is ended exactly once: inside its expiration handler, as UIKit requires, or when the work
/// is done, whichever comes first. A refused one counts as expired from the start.
@MainActor
final class BackgroundTaskHandle {
    private let source: BackgroundTaskSource
    private var identifier = UIBackgroundTaskIdentifier.invalid
    private var isEndRequested = false
    /// No background time was given, and none will be.
    private(set) var wasRefused = false

    /// `onExpiration` returns once the task may be ended, or gives up waiting for that.
    init(_ source: BackgroundTaskSource, name: String, onExpiration: @escaping @MainActor @Sendable () -> Void) {
        self.source = source
        identifier = source.begin(name) { [weak self] in
            onExpiration()
            self?.endOnce()
        }
        if identifier == .invalid {
            // UIKit never calls the expiration handler of a task it refused.
            wasRefused = true
            onExpiration()
        } else if isEndRequested {
            // It expired before the identifier was known.
            endOnce()
        }
    }

    func endOnce() {
        isEndRequested = true
        guard identifier != .invalid else { return }
        source.end(identifier)
        identifier = .invalid
    }
}

/// The steps that may hold an App Group lock. iOS kills an app suspended while it holds one, so none begins once the
/// background time ran out, and it is given back only after those under way have unwound.
final class ExpiringSteps: @unchecked Sendable {
    /// Seconds an expiration waits for them at most, as UIKit kills an app that stays in its handler.
    static let grace: TimeInterval = 1

    private let condition = NSCondition()
    // Both under `condition`.
    private var hasExpired = false
    private var active = 0

    var isExpired: Bool {
        condition.withLock { hasExpired }
    }

    /// `false` once expired, when the step must not begin. Each `true` is followed by one `leave`, off the main thread.
    func enter() -> Bool {
        condition.withLock {
            guard !hasExpired else { return false }
            active += 1
            return true
        }
    }

    func leave() {
        condition.withLock {
            active -= 1
            if active == 0 { condition.broadcast() }
        }
    }

    func expire() {
        condition.withLock { hasExpired = true }
    }

    /// Blocks the calling thread, as an expiration handler has to, until no step is under way or `timeout` passed.
    /// Returns whether none is.
    @discardableResult
    func waitUntilIdle(timeout: TimeInterval = grace) -> Bool {
        let deadline = Date(timeIntervalSinceNow: timeout)
        condition.lock()
        defer { condition.unlock() }
        while active > 0, condition.wait(until: deadline) {}
        return active == 0
    }
}
