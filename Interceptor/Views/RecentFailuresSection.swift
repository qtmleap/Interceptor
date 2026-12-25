import Mudmouth
import MudmouthHTTPHooks
import SwiftUI

/// One host's exchanges that never completed. Only the host, a fixed category and the time are known.
struct RecentFailuresSection: View {
    let failures: [CaptureFailure]

    /// The host's failures, newest first.
    nonisolated static func failures(_ all: [CaptureFailure], host: String) -> [CaptureFailure] {
        all.filter { $0.host.caseInsensitiveCompare(host) == .orderedSame }.sorted { $0.date > $1.date }
    }

    var body: some View {
        Section("Recent Failures") {
            ForEach(failures) { failure in
                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.message(for: failure.reason))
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

    private static func message(for reason: String) -> LocalizedStringKey {
        switch HTTPExchangeFailureReason(rawValue: reason) {
            case .aborted: "CAPTURE_FAILURE_ABORTED"
            case .upstreamReset: "CAPTURE_FAILURE_UPSTREAM_RESET"
            case .badGateway: "CAPTURE_FAILURE_BAD_GATEWAY"
            case .gatewayTimeout: "CAPTURE_FAILURE_GATEWAY_TIMEOUT"
            case nil: "CAPTURE_FAILURE_OTHER"
        }
    }
}
