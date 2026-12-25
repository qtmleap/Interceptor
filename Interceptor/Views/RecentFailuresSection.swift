import Mudmouth
import MudmouthHTTPHooks
import SwiftUI

/// The host's failures on their own screen, so they never push the recorded requests away.
struct RecentFailuresView: View {
    let host: String
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var client: Tuberose
    @State private var failures: [CaptureFailure] = []
    @State private var isLoaded = false

    init(host: String) {
        self.host = host
    }

    var body: some View {
        List {
            RecentFailuresSection(failures: failures)
        }
        .listStyle(.plain)
        .overlay {
            if isLoaded, failures.isEmpty {
                ContentUnavailableView("No Recent Failures", systemImage: "checkmark.circle")
            }
        }
        .coalescedReload(revision: client.historyRevision, restart: scenePhase == .active) {
            await reload()
        }
        .refreshable { await reload() }
        .navigationTitle("Recent Failures")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func reload() async {
        // The trigger also fires on the way out of the foreground.
        guard scenePhase == .active else { return }
        let (host, source) = (host, client.captureFailures)
        let loaded = await Task.detached { RecentFailuresSection.failures(source.recent(), host: host) }.value
        guard !Task.isCancelled else { return }
        failures = loaded
        isLoaded = true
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
            case nil: "CAPTURE_FAILURE_OTHER"
        }
    }
}
