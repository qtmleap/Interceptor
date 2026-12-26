import SwiftUI

/// The first thing that keeps the browser from showing what it should, with a way to open the package database again.
struct PluginBrowserErrors: View {
    let controller: AutomationController
    var queryError: Error?

    var body: some View {
        let openError = controller.packageCatalogOpenError
        if let error = controller.storeError ?? controller.installationError ?? controller.packageCatalogError ?? controller.actionError
            ?? queryError ?? openError
        {
            Section {
                Text(LocalizedStringKey(PluginBrowserMessage.key(for: error))).foregroundStyle(AutomationStatusColor.error)
                if openError != nil {
                    Button("AUTO_BROWSER_RETRY") { Task { await controller.retryPackageCatalog() } }
                        .accessibilityIdentifier("plugins.catalog.retry")
                }
            }
            .accessibilityIdentifier("plugins.error")
        }
    }
}
