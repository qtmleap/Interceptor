import SwiftUI

/// Runs one load at a time. Requests made while it runs collapse into a single trailing run, so a busy history can
/// delay a reload but never cancel or starve it.
@MainActor
final class ReloadSignal {
    private var continuation: AsyncStream<Void>.Continuation?

    func request() {
        continuation?.yield()
    }

    /// Loads once, then again after each batch of requests, until the calling task is cancelled.
    func run(_ load: () async -> Void) async {
        let (requests, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
        self.continuation = continuation
        continuation.yield()
        for await _ in requests {
            // A request buffered before the cancellation may still arrive.
            guard !Task.isCancelled else { return }
            await load()
        }
    }
}

private struct CoalescedReload<Restart: Equatable>: ViewModifier {
    let revision: Int
    let restart: Restart
    let load: () async -> Void
    @State private var signal = ReloadSignal()

    func body(content: Content) -> some View {
        content
            .onChange(of: revision) { signal.request() }
            .task(id: restart) { await signal.run(load) }
    }
}

/// Pull to refresh runs in a task of its own, which leaving the foreground does not cancel.
private struct ForegroundRefreshable: ViewModifier {
    let load: () async -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var refresh: Task<Void, Never>?

    func body(content: Content) -> some View {
        content
            .refreshable {
                let task = Task { await load() }
                refresh = task
                await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { refresh?.cancel() }
            }
    }
}

extension View {
    /// `refreshable`, given up on once the app is no longer active.
    func foregroundRefreshable(_ load: @escaping () async -> Void) -> some View {
        modifier(ForegroundRefreshable(load: load))
    }

    /// Loads on appear and again when `restart` changes, which cancels a load in flight. A change of `revision` only
    /// asks for another load after the current one.
    func coalescedReload(revision: Int, restart: some Equatable, load: @escaping () async -> Void) -> some View {
        modifier(CoalescedReload(revision: revision, restart: restart, load: load))
    }
}
