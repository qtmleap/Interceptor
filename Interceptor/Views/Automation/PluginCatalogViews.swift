import AutomationCore
import SwiftUI

extension View {
    /// Reads the rows again whenever `request` changes, which abandons the read under way.
    func catalogRows(_ query: PluginBrowserCatalogQuery, _ request: PluginBrowserCatalogRequest?,
                     from model: PluginBrowserModel) -> some View
    {
        task(id: request) { await query.load(request, from: model) }
    }
}

struct PluginCatalogPackagesView: View {
    let model: PluginBrowserModel
    let sourceURL: RepositoryURL
    let category: PluginBrowserCategory
    @State private var query = ""
    @State private var listed = PluginBrowserCatalogQuery()
    private var current: RepositoryRecord? {
        model.controller.repositories.first { $0.url == sourceURL }
    }

    var body: some View {
        List {
            PluginBrowserErrors(controller: model.controller, queryError: listed.readError)
            if current != nil {
                ForEach(listed.rows, id: \.id) { item in
                    PluginCatalogPackageLink(model: model, item: item, identifier: "plugins.catalog.package." + item.id.manifestID.uuidString)
                }
                // Not before the first answer, which would claim there is nothing while it is still being read.
                if let answered = listed.answered {
                    if listed.rows.isEmpty {
                        PluginPackagesEmpty(query: answered.query, installed: false)
                    }
                } else {
                    ProgressView("AUTO_BROWSER_LOADING").accessibilityIdentifier("plugins.loading")
                }
            } else {
                Text("AUTO_BROWSER_SOURCE_UNAVAILABLE")
            }
        }
        .listStyle(.plain)
        .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: Text("AUTO_BROWSER_SEARCH"))
        .navigationTitle(category.name.map { Text(verbatim: $0) } ?? Text("AUTO_BROWSER_UNCATEGORIZED"))
        .navigationBarTitleDisplayMode(.inline)
        .accessibilityIdentifier("plugins.catalog")
        .catalogRows(listed, current.map {
            model.catalogRequest(query: query, source: $0.url.canonical, category: .category(category.name))
        }, from: model)
    }
}

/// One cached catalog row: source-qualified identity, detail navigation, installed check and source hint.
struct PluginCatalogPackageLink: View {
    let model: PluginBrowserModel
    let item: PluginBrowserCatalogPackage
    let identifier: String

    var body: some View {
        NavigationLink {
            PluginPackageDetailView(model: model, family: item.id, sourceURL: item.record?.url)
        } label: {
            PluginPackageRow(name: item.name, author: item.author, version: item.version,
                             summary: item.summary ?? "", isInstalled: item.installed != nil)
                .accessibilityHint(Text(verbatim: item.record?.displayName ?? item.id.source))
        }
        .accessibilityIdentifier(identifier)
    }
}

/// Global search over the cached catalogs. Never fetches, queues, installs or enables.
struct PluginPackageSearchView: View {
    let model: PluginBrowserModel
    @Binding var query: String
    var includesSearchField = true
    @State private var found = PluginBrowserCatalogQuery()

    var body: some View {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // Nothing is asked for an empty field, and what an earlier one found is not shown for it.
        let results = trimmed.isEmpty ? [] : found.rows
        let loaded = model.controller.isLoaded
        List {
            PluginBrowserErrors(controller: model.controller, queryError: found.readError)
            if !loaded {
                ProgressView("AUTO_BROWSER_LOADING").accessibilityIdentifier("plugins.loading")
            }
            if model.isRefreshing {
                ProgressView("AUTO_BROWSER_REFRESHING").accessibilityIdentifier("plugins.refreshing")
            } else if !model.refreshErrors.isEmpty {
                Text("AUTO_BROWSER_REFRESH_FAILED").foregroundStyle(AutomationStatusColor.error)
            }
            ForEach(results) { item in
                PluginCatalogPackageLink(model: model, item: item, identifier: "plugins.search.package." + item.id.source + "|" + item.id.manifestID.uuidString)
            }
        }
        .listStyle(.plain)
        .navigationTitle("AUTO_BROWSER_SEARCH_TAB")
        .navigationBarTitleDisplayMode(.large)
        .modifier(PluginStableSearch(isEnabled: includesSearchField, text: $query))
        .accessibilityIdentifier("plugins.search")
        .catalogRows(found, trimmed.isEmpty ? nil : model.catalogRequest(query: trimmed), from: model)
    }
}
