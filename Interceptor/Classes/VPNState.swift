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

/// Where the VPN state comes from; tests replace it.
struct VPNStatusSource: Sendable {
    /// The last known status, for views.
    var observed: @MainActor @Sendable () -> NEVPNStatus
    /// The status read from the VPN configuration again.
    var current: @MainActor @Sendable () async -> NEVPNStatus
    var lastDisconnectError: @MainActor @Sendable () async -> (any Error)?

    static func live(_ mudmouth: Mudmouth) -> VPNStatusSource {
        VPNStatusSource(
            observed: { mudmouth.vpnStatus },
            current: { await mudmouth.currentVPNStatus() },
            lastDisconnectError: { await mudmouth.fetchLastDisconnectError() },
        )
    }
}

/// Stopping the tunnel is only a request, so callers wait until it has taken effect.
struct VPNStopWaiter: Sendable {
    var interval: Duration = .milliseconds(500)
    var attempts = 20
    var sleep: @MainActor @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }

    /// `false` when the tunnel was still active after the last attempt.
    @MainActor
    func waitUntilStopped(_ status: @MainActor () async -> NEVPNStatus) async -> Bool {
        for attempt in 0 ..< attempts {
            if await status().isStopped { return true }
            if attempt + 1 < attempts { await sleep(interval) }
        }
        return false
    }
}
