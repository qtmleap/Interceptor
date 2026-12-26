import Foundation
import Mudmouth
import Observation
import SwiftData

/// The capture history store. A store that cannot be opened is never reset without the user asking for it.
///
/// The store is opened off the main actor, as migrating a large one takes long enough for the launch watchdog. Opening
/// and recovery are serialized by `state`: the first open, a retry and a reset never overlap.
///
/// `Tuberose` reaches the history only through `withHistoryContainer`, so that recovery refuses its new readers and a
/// reset waits for the ones already admitted. Screens use the published `container`, which exists only while ready.
@MainActor @Observable
final class HistoryStorage {
    enum State: Equatable {
        /// The first open, started at launch, has not settled yet.
        case opening
        case retrying, resetting, ready, failed
    }

    enum ResetResult: Equatable {
        case completed
        /// Nothing was deleted because the tunnel could not be confirmed stopped.
        case captureStillActive
        case failed
        /// Another recovery step is running, or the store is already open.
        case refused
    }

    /// The app's store. Auto Connect also asks it whether recovery is in progress.
    static let shared = HistoryStorage()

    /// The history is closed for recovery.
    struct Unavailable: LocalizedError {
        var errorDescription: String? {
            String(localized: "STORAGE_UNAVAILABLE_TITLE")
        }
    }

    private(set) var state = State.opening
    private(set) var container: ModelContainer?
    private(set) var failure: String?
    /// Advances with every attempt to reset the store. What was read under an earlier one is obsolete.
    private(set) var storeGeneration = 0
    @ObservationIgnored private var activeReaders = 0
    /// The latest open that `init` or `retry` started.
    @ObservationIgnored private var opening: Task<Void, Never>?
    /// The reset waiting for the last reader. There is one reset at a time.
    @ObservationIgnored private var drain: CheckedContinuation<Void, Never>?
    /// Stands in behind the recovery screen so views always have a container.
    @ObservationIgnored private(set) lazy var fallback = HistoryStorage.inMemoryContainer()

    private let openStore: @Sendable () throws -> ModelContainer
    private let resetStore: @MainActor (ErasureSession) async throws -> Void
    /// The recent capture failures, kept apart from the store but part of the history all the same.
    private let failures: CaptureFailureSource
    /// Tells the app that a reset opened an empty store but could not erase everything.
    private let onPartialResetFailure: @MainActor (String) -> Void
    /// A reset is an erasure of the history, which the screens have to be told of when cut short.
    private let erasures: HistoryErasureLedger
    private let backgroundTasks: BackgroundTaskSource
    private let stopCapture: @MainActor () -> Void
    private let checkVPNStatus: @MainActor () async -> VPNStatusQueryResult
    private let waiter: VPNStopWaiter

    var canRetry: Bool {
        state == .failed
    }

    var canReset: Bool {
        state == .failed
    }

    init(
        open: @escaping @Sendable () throws -> ModelContainer = { try ModelContainer.openShared() },
        reset: @escaping @MainActor (ErasureSession) async throws -> Void = {
            try await HistoryStorage.erasePersistedStore(in: $0)
        },
        failures: CaptureFailureSource = .live,
        // To `Tuberose`, as the recovery screen is gone once the store is open.
        onPartialResetFailure: @escaping @MainActor (String) -> Void = { Tuberose.default.pendingDataErasureError = $0 },
        // Through `Tuberose`, so a requested stop is not reported as a dropped tunnel.
        stopCapture: @escaping @MainActor () -> Void = { Tuberose.default.stopVPNTunnel() },
        erasures: HistoryErasureLedger? = nil,
        backgroundTasks: BackgroundTaskSource = .live,
        checkVPNStatus: @escaping @MainActor () async -> VPNStatusQueryResult = { await Mudmouth.default.queryVPNStatus() },
        waiter: VPNStopWaiter = VPNStopWaiter(),
    ) {
        openStore = open
        resetStore = reset
        self.failures = failures
        self.onPartialResetFailure = onPartialResetFailure
        self.stopCapture = stopCapture
        self.erasures = erasures ?? .shared
        self.backgroundTasks = backgroundTasks
        self.checkVPNStatus = checkVPNStatus
        self.waiter = waiter
        opening = Task { await self.open() }
    }

    /// Erasing the store waits for the lock shared with the tunnel, so it runs off the main actor. Tests replace it.
    static func erasePersistedStore(
        in session: ErasureSession,
        _ store: @escaping ErasureSession.CancellableWork = { try ModelContainer.resetSharedStore(shouldCancel: $0) },
    ) async throws {
        try await session.run(store)
    }

    /// Returns once the open started by `init` or `retry` has settled.
    func waitForOpen() async {
        await opening?.value
    }

    /// The open started at launch is not a recovery, so what needs the store then waits rather than be refused.
    func waitForInitialOpen() async {
        guard state == .opening else { return }
        await waitForOpen()
    }

    /// Lends the open store to `body`, along with the generation it belongs to. The container must not outlive the call,
    /// and `body` must not reset the store. Throws `Unavailable` unless the store is ready once the first open settled.
    func withHistoryContainer<T>(
        _ body: @MainActor (ModelContainer, _ generation: Int) async throws -> T,
    ) async throws -> T {
        await waitForInitialOpen()
        guard state == .ready, let container else { throw Unavailable() }
        activeReaders += 1
        defer { endRead() }
        return try await body(container, storeGeneration)
    }

    /// Whether what was read under `generation` may still be applied.
    func isCurrent(_ generation: Int) -> Bool {
        state == .ready && generation == storeGeneration
    }

    #if DEBUG
    /// Sends an open store back to recovery. The app has no such transition; tests use it to reset under a reader.
    func simulateStoreFailure() {
        guard state == .ready else { return }
        container = nil
        state = .failed
    }
    #endif

    func retry() {
        guard canRetry else { return }
        state = .retrying
        opening = Task { await self.open() }
    }

    /// Destructive: stops capture, erases the history once the tunnel is down, then opens an empty store.
    @discardableResult
    func reset() async -> ResetResult {
        guard canReset else { return .refused }
        // Set before the first suspension, so nothing else starts meanwhile.
        state = .resetting
        stopCapture()
        // A status that cannot be read counts as running: resetting under a live tunnel would corrupt the store.
        guard await waiter.wait(until: { await checkVPNStatus().isStopped }) else {
            state = .failed
            return .captureStillActive
        }
        // Readers admitted before recovery began may still be using the store.
        await drainReaders()
        container = nil
        // Counted before the attempt: a reset that fails may already have deleted a part.
        storeGeneration += 1
        // Held until the new store is open.
        let session = ErasureSession(backgroundTasks)
        defer { session.end() }
        let erasure = erasures.begin(.history)
        do {
            try await resetStore(session)
        } catch {
            erasures.finish(erasure, succeeded: false)
            failure = error.localizedDescription
            state = .failed
            return .failed
        }
        // The store is gone by now, so failing to clear these is reported without keeping the new one closed.
        var failureLogError: (any Error)?
        do { try await session.run(failures.clear) } catch { failureLogError = error }
        erasures.finish(erasure, succeeded: failureLogError == nil)
        await open()
        if let failureLogError {
            onPartialResetFailure(DataErasureFailure(failures: [(.failureLog, failureLogError)]).localizedDescription)
        }
        return state == .ready ? .completed : .failed
    }

    private func drainReaders() async {
        guard activeReaders > 0 else { return }
        await withCheckedContinuation { drain = $0 }
    }

    private func endRead() {
        activeReaders -= 1
        guard activeReaders == 0 else { return }
        drain?.resume()
        drain = nil
    }

    /// Only for the one that moved `state` to `.opening`, `.retrying` or `.resetting`, which it leaves when done.
    private func open() async {
        do {
            container = try await detachedCancellable(openStore)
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
