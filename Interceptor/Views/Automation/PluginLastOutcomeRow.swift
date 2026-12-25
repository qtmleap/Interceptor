import AutomationCore
import SwiftUI

extension PluginDiagnosticEntry {
    /// The newest entry that concerns a plugin: its own, or one known only by a host it declares.
    static func latest(in entries: [PluginDiagnosticEntry], revisionID: String, hosts: Set<String>) -> PluginDiagnosticEntry? {
        entries
            .filter { entry in
                entry.pluginID.map { $0 == revisionID } ?? hosts.contains(entry.host)
            }
            .max { $0.lastAt < $1.lastAt }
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
                }
                .font(.footnote)
                .monospacedDigit()
            } else {
                Text("PLUGIN_NO_RESULT")
            }
        }
        .accessibilityIdentifier("plugins.lastResult")
        .task(id: scenePhase) { await reload() }
    }

    private func reload() async {
        let entries = await Task.detached { PluginExecutionDiagnosticsStore.shared.entries() }.value
        latest = PluginDiagnosticEntry.latest(in: entries, revisionID: revision.id, hosts: hosts)
    }
}
