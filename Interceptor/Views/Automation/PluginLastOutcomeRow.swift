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

/// What happened the last time the tunnel ran this plugin.
struct PluginLastOutcomeRow: View {
    let revision: InstalledRevision
    @Environment(\.scenePhase) private var scenePhase
    @State private var latest: PluginDiagnosticEntry?

    private var hosts: Set<String> {
        let manifest = revision.package.manifest
        let destinations = manifest.outbound.values.compactMap { URL(string: $0.url)?.host }
        return Set(manifest.matches.flatMap(\.hosts)).union(destinations)
    }

    var body: some View {
        LabeledContent("PLUGIN_LAST_RESULT") {
            if let latest {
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
            } else {
                Text("PLUGIN_NO_RESULT")
            }
        }
        .accessibilityIdentifier("plugins.lastResult")
        // Leaving the foreground or the screen cancels the read in flight.
        .task(id: scenePhase == .active) { await reload() }
    }

    private func reload() async {
        guard scenePhase == .active else { return }
        let entries: [PluginDiagnosticEntry]
        do {
            entries = try await detachedCancellable { try PluginExecutionDiagnosticsStore.shared.loadEntries() }
        } catch is CancellationError {
            // Says nothing about the outcomes, so what is shown stays.
            return
        } catch {
            // Damaged storage shows nothing until the diagnostics are deleted.
            entries = []
        }
        guard !Task.isCancelled else { return }
        latest = PluginDiagnosticEntry.latest(in: entries, revisionID: revision.id, hosts: hosts)
    }
}
