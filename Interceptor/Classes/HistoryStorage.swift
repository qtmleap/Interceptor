import Mudmouth
import NetworkExtension
import Observation
import SwiftData

/// The capture history store. A store that cannot be opened is never reset without the user asking for it.
///
/// Recovery is serialized by `state`: a retry and a reset never overlap.
@MainActor @Observable
final class HistoryStorage {
    enum State: Equatable {
        case idle, retrying, resetting, ready, failed
    }

    enum ResetResult: Equatable {
        case completed
        /// Nothing was deleted because the tunnel did not stop.
        case captureStillActive
        case failed
        /// Another recovery step is running, or the store is already open.
        case refused
    }

    private(set) var state = State.idle
    private(set) var container: ModelContainer?
    private(set) var failure: String?
    /// Stands in behind the recovery screen so views always have a container.
    @ObservationIgnored private(set) lazy var fallback = HistoryStorage.inMemoryContainer()

    private let openStore: @MainActor () throws -> ModelContainer
    private let resetStore: @MainActor () throws -> Void
    private let stopCapture: @MainActor () -> Void
    private let checkVPNStatus: @MainActor () async -> NEVPNStatus
    private let waiter: VPNStopWaiter

    var canRetry: Bool {
        state == .idle || state == .failed
    }

    var canReset: Bool {
        state == .idle || state == .failed
    }

    init(
        open: @escaping @MainActor () throws -> ModelContainer = { try ModelContainer.openShared() },
        reset: @escaping @MainActor () throws -> Void = { try ModelContainer.resetSharedStore() },
        // Through `Tuberose`, so a requested stop is not reported as a dropped tunnel.
        stopCapture: @escaping @MainActor () -> Void = { Tuberose.default.stopVPNTunnel() },
        checkVPNStatus: @escaping @MainActor () async -> NEVPNStatus = { await Mudmouth.default.currentVPNStatus() },
        waiter: VPNStopWaiter = VPNStopWaiter(),
    ) {
        openStore = open
        resetStore = reset
        self.stopCapture = stopCapture
        self.checkVPNStatus = checkVPNStatus
        self.waiter = waiter
        retry()
    }

    func retry() {
        guard canRetry else { return }
        state = .retrying
        open()
    }

    /// Destructive: stops capture, erases the history once the tunnel is down, then opens an empty store.
    @discardableResult
    func reset() async -> ResetResult {
        guard canReset else { return .refused }
        // Set before the first suspension, so nothing else starts meanwhile.
        state = .resetting
        stopCapture()
        guard await waiter.waitUntilStopped(checkVPNStatus) else {
            state = .failed
            return .captureStillActive
        }
        do {
            try resetStore()
        } catch {
            failure = error.localizedDescription
            state = .failed
            return .failed
        }
        open()
        return state == .ready ? .completed : .failed
    }

    private func open() {
        do {
            container = try openStore()
            failure = nil
            state = .ready
        } catch {
            failure = error.localizedDescription
            state = .failed
        }
    }

    private static func inMemoryContainer() -> ModelContainer {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        do {
            return try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        } catch {
            fatalError("An in-memory store cannot be created: \(error)")
        }
    }
}
