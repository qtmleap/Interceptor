import Mudmouth
import NetworkExtension

extension NEVPNStatus {
    /// No tunnel process can be using the shared store.
    var isStopped: Bool {
        self == .disconnected || self == .invalid
    }

    /// Start and stop controls wait these out.
    var isTransitioning: Bool {
        self == .connecting || self == .disconnecting || self == .reasserting
    }

    /// The tunnel is up or on its way up.
    var isCaptureRunning: Bool {
        self == .connected || self == .connecting || self == .reasserting
    }
}

extension VPNStatusQueryResult {
    /// Only a status that was actually read can prove that the tunnel is down.
    var isStopped: Bool {
        guard case let .status(status) = self else { return false }
        return status.isStopped
    }
}

/// Stands in for Mudmouth's start in tests. Like it, it starts nothing, without an error, when `shouldStart` says no.
typealias VPNStart = @MainActor (_ shouldStart: (@MainActor @Sendable () -> Bool)?) async throws -> Void

/// Where the VPN state comes from; tests replace it.
struct VPNStatusSource: Sendable {
    /// The last known status, for views.
    var observed: @MainActor @Sendable () -> NEVPNStatus
    /// The status read from the VPN configuration again.
    var current: @MainActor @Sendable () async -> NEVPNStatus
    /// Like `current`, but a status that cannot be read stays `.unavailable`. Only this can prove a stop.
    var query: @MainActor @Sendable () async -> VPNStatusQueryResult
    var lastDisconnectError: @MainActor @Sendable () async -> (any Error)?

    static func live(_ mudmouth: Mudmouth) -> VPNStatusSource {
        VPNStatusSource(
            observed: { mudmouth.vpnStatus },
            current: { await mudmouth.currentVPNStatus() },
            query: { await mudmouth.queryVPNStatus() },
            lastDisconnectError: { await mudmouth.fetchLastDisconnectError() },
        )
    }
}

/// Stopping the tunnel is only a request, so callers wait until it has taken effect.
struct VPNStopWaiter: Sendable {
    var interval: Duration = .milliseconds(500)
    var attempts = 20
    var sleep: @MainActor @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// `false` when the last attempt still could not tell that the tunnel is down.
    @MainActor
    func wait(until isStopped: @MainActor () async -> Bool) async -> Bool {
        for attempt in 0 ..< attempts {
            if await isStopped() { return true }
            if attempt + 1 < attempts { await sleep(interval) }
        }
        return false
    }
}
