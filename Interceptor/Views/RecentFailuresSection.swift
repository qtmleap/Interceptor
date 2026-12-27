import Mudmouth
import MudmouthHTTPHooks
import SwiftUI

/// The failures last read, and whether the latest read worked.
struct RecentFailuresState {
    /// From the last read that worked. A failed one keeps them.
    private(set) var failures: [CaptureFailure] = []
    /// Why the latest read failed.
    private(set) var error: (any Error)?
    private var hasRead = false

    /// Only a read that worked can tell that nothing failed.
    var isConfirmedEmpty: Bool {
        hasRead && error == nil && failures.isEmpty
    }

    mutating func resolve(_ result: Result<[CaptureFailure], any Error>) {
        switch result {
            case let .success(loaded):
                failures = loaded
                error = nil
                hasRead = true
            case let .failure(readError):
                error = readError
        }
    }

    /// Reads off the main actor.
    nonisolated static func read(_ source: CaptureFailureSource) async -> Result<[CaptureFailure], any Error> {
        await Task.detached { Result { try source.recent() } }.value
    }
}

/// Says in a list that the failures could not be read, above whatever is still shown.
struct RecentFailuresErrorRow: View {
    let retry: () -> Void

    var body: some View {
        HStack {
            Label("Unable to Load Recent Failures", systemImage: "exclamationmark.triangle")
            Spacer(minLength: 8)
            Button("Retry", action: retry)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("recentFailures.retry")
        }
    }
}

/// The host's failures on their own screen, so they never push the recorded requests away.
struct RecentFailuresView: View {
    let host: String
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var client: Tuberose
    @State private var state = RecentFailuresState()
    @State private var attempt = 0

    /// What restarts the load from the beginning.
    private struct ReloadTrigger: Equatable {
        let isActive: Bool
        let attempt: Int
    }

    init(host: String) {
        self.host = host
    }

    var body: some View {
        List {
            if state.error != nil, !state.failures.isEmpty {
                RecentFailuresErrorRow { attempt += 1 }
            }
            RecentFailuresSection(failures: state.failures)
        }
        .listStyle(.plain)
        .overlay {
            if state.isConfirmedEmpty {
                ContentUnavailableView("No Recent Failures", systemImage: "checkmark.circle")
            } else if let error = state.error, state.failures.isEmpty {
                LoadFailureView(title: "Unable to Load Recent Failures", error: error) { attempt += 1 }
            }
        }
        .coalescedReload(revision: client.historyRevision,
                         restart: ReloadTrigger(isActive: scenePhase == .active, attempt: attempt))
        {
            await reload()
        }
        .refreshable { await reload() }
        .navigationTitle("Recent Failures")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func reload() async {
        // The trigger also fires on the way out of the foreground.
        guard scenePhase == .active else { return }
        let loaded = await RecentFailuresState.read(client.captureFailures)
        guard !Task.isCancelled else { return }
        state.resolve(loaded.map { RecentFailuresSection.failures($0, host: host) })
    }
}

/// One host's exchanges that never completed. Only the host, a fixed category and the time are known.
struct RecentFailuresSection: View {
    let failures: [CaptureFailure]

    /// The host's failures, newest first.
    nonisolated static func failures(_ all: [CaptureFailure], host: String) -> [CaptureFailure] {
        all.filter { $0.host.caseInsensitiveCompare(host) == .orderedSame }.sorted { $0.date > $1.date }
    }

    var body: some View {
        Section {
            ForEach(failures) { failure in
                VStack(alignment: .leading, spacing: 2) {
                    Text(LocalizedStringKey(Self.messageKey(for: failure.reason)))
                    HStack {
                        Text(failure.host)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(failure.date.formatted(date: .abbreviated, time: .standard))
                            .monospacedDigit()
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    /// The localization key that explains a failure category.
    nonisolated static func messageKey(for reason: String) -> String {
        switch HTTPExchangeFailureReason(rawValue: reason) {
            case .aborted: "CAPTURE_FAILURE_ABORTED"
            case .upstreamReset: "CAPTURE_FAILURE_UPSTREAM_RESET"
            case .badGateway: "CAPTURE_FAILURE_BAD_GATEWAY"
            case .gatewayTimeout: "CAPTURE_FAILURE_GATEWAY_TIMEOUT"
            case .tlsClientRejected: "CAPTURE_FAILURE_TLS_CLIENT_REJECTED"
            case .tlsUpstreamFailed: "CAPTURE_FAILURE_TLS_UPSTREAM_FAILED"
            case .unsupportedUpgrade: "CAPTURE_FAILURE_UNSUPPORTED_UPGRADE"
            case nil: "CAPTURE_FAILURE_OTHER"
        }
    }
}
