import AutomationCore
import SwiftUI

extension PluginDiagnosticEntry {
    /// The newest entry recorded for this revision. Only when there is none, the newest one for a declared host,
    /// which may have come from any plugin there and must be labelled as such. Another revision's entry never counts.
    static func latest(in entries: [PluginDiagnosticEntry], revisionID: String, hosts: Set<String>) -> PluginDiagnosticEntry? {
        let key = PluginExecutionDiagnosticsStore.key(forRevision: revisionID)
        let newest = { (candidates: [PluginDiagnosticEntry]) in candidates.max { $0.lastAt < $1.lastAt } }
        return newest(entries.filter { $0.pluginID == key })
            ?? newest(entries.filter { $0.pluginID == nil && hosts.contains($0.host) })
    }
}

/// What the row knows about the last run.
enum PluginLastOutcomeState: Equatable {
    case loading
    /// `nil` when nothing is recorded.
    case loaded(PluginDiagnosticEntry?)
    /// The outcomes could not be read, which is not the same as there being none.
    case unreadable

    /// What is shown after another read ended in `result`.
    func applying(_ result: Result<PluginDiagnosticEntry?, any Error>) -> Self {
        switch result {
            case let .success(entry): return .loaded(entry)
            // Says nothing about the outcomes.
            case .failure(is CancellationError): return self
            // Damaged or unreachable storage does not mend by itself, so what was read earlier is not kept.
            case .failure(is PluginExecutionDiagnosticsError), .failure(is DecodingError): return .unreadable
            case .failure:
                // A busy tunnel, for one, so an outcome already shown stays.
                guard case .loaded(.some) = self else { return .unreadable }
                return self
        }
    }
}

/// What happened the last time the tunnel ran this plugin.
struct PluginLastOutcomeRow: View {
    let revision: InstalledRevision
    @Environment(\.scenePhase) private var scenePhase
    @State private var state = PluginLastOutcomeState.loading
    /// The revision `state` is about.
    @State private var loadedRevisionID: String?
    @State private var retries = 0

    private struct Reload: Equatable {
        let isActive: Bool
        let revisionID: String
        let retries: Int
    }

    private var hosts: Set<String> {
        let manifest = revision.package.manifest
        let destinations = manifest.outbound.values.compactMap { URL(string: $0.url)?.host }
        return Set(manifest.matches.flatMap(\.hosts)).union(destinations)
    }

    var body: some View {
        LabeledContent("PLUGIN_LAST_RESULT") {
            switch state {
                case .loading:
                    ProgressView()
                case .loaded(nil):
                    Text("PLUGIN_NO_RESULT")
                case let .loaded(latest?):
                    outcome(latest)
                case .unreadable:
                    VStack(alignment: .trailing) {
                        Text("PLUGIN_RESULT_UNREADABLE")
                        Button("Retry") {
                            state = .loading
                            retries += 1
                        }
                    }
            }
        }
        .accessibilityIdentifier("plugins.lastResult")
        // Leaving the foreground or the screen cancels the read in flight.
        .task(id: Reload(isActive: scenePhase == .active, revisionID: revision.id, retries: retries)) { await reload() }
    }

    private func outcome(_ latest: PluginDiagnosticEntry) -> some View {
        VStack(alignment: .trailing) {
            Text(LocalizedStringKey(latest.lastOutcome.localizationKey))
            Text(verbatim: "\(latest.host) · \(latest.lastOutcomeCount.formatted())")
            Text(latest.lastAt, format: .dateTime.month().day().hour().minute())
            if latest.pluginID == nil {
                Text("PLUGIN_RESULT_HOST_WIDE")
                    .foregroundStyle(.secondary)
            }
        }
        .font(.footnote)
        .monospacedDigit()
    }

    private func reload() async {
        guard scenePhase == .active else { return }
        if loadedRevisionID != revision.id {
            loadedRevisionID = revision.id
            state = .loading
        }
        let result: Result<PluginDiagnosticEntry?, any Error>
        do {
            let entries = try await detachedCancellable { try PluginExecutionDiagnosticsStore.shared.loadEntries() }
            result = .success(PluginDiagnosticEntry.latest(in: entries, revisionID: revision.id, hosts: hosts))
        } catch {
            result = .failure(error)
        }
        guard !Task.isCancelled else { return }
        state = state.applying(result)
    }
}
