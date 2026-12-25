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

extension View {
    /// Loads on appear and again when `restart` changes, which cancels a load in flight. A change of `revision` only
    /// asks for another load after the current one.
    func coalescedReload(revision: Int, restart: some Equatable, load: @escaping () async -> Void) -> some View {
        modifier(CoalescedReload(revision: revision, restart: restart, load: load))
    }
}
