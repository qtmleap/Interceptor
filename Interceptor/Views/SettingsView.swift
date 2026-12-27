//
//  SettingsView.swift
//  Interceptor
//
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import LicenseList
import Mudmouth
import QuantumLeap
import SafariServices
import SwiftUI
import SwiftUIIntrospect

struct SettingsView: View {
    /// `requestReview()` may silently show nothing, so the explicit button opens the App Store review page.
    private static let writeReviewURL = URL(string: "https://apps.apple.com/app/id6749347474?action=write-review")
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var client: Tuberose
    @State private var showCaptureSetup = false
    @State private var showDataUse = false
    @State private var showPlugins = false

    var body: some View {
        Form(content: {
            supportSection
            QuantumLeap.VPNSettingList()
            QuantumLeap.Tools()
            Section {
                Button { showPlugins = true } label: {
                    SettingsRowLabel("AUTO_PLUGINS", symbol: "shippingbox.fill", color: .indigo, accessory: .disclosure)
                }
                .foregroundStyle(.primary)
                .accessibilityIdentifier("settings.plugins")
            }
            Section {
                Button { showDataUse = true } label: {
                    SettingsRowLabel("Data Use & Consent", symbol: "hand.raised.fill", color: .blue, accessory: .disclosure)
                }
                .foregroundStyle(.primary)
                Link(destination: URL(string: "https://qleap.jp/term/eula")!) {
                    SettingsRowLabel("Terms of Service", symbol: "doc.text.fill", color: .gray, accessory: .externalLink)
                }
                .foregroundStyle(.primary)
                Link(destination: URL(string: "https://qleap.jp/term/interceptor_privacy_policy")!) {
                    SettingsRowLabel("Privacy Policy", symbol: "shield.lefthalf.filled", color: .cyan, accessory: .externalLink)
                }
                .foregroundStyle(.primary)
                Link(destination: URL(string: "https://qleap.jp")!) {
                    SettingsRowLabel("Developers", symbol: "person.fill", color: .orange, accessory: .externalLink)
                }
                .foregroundStyle(.primary)
                NavigationLink {
                    LicenseListView().licenseListViewStyle(PluginLicenseListStyle())
                        .licenseViewStyle(InlineRepositoryLicenseViewStyle())
                        .navigationTitle("Licenses")
                        .navigationBarTitleDisplayMode(.inline)
                } label: {
                    Label(systemName: "checkmark.seal.fill", color: .mint, title: { Text("Licenses") })
                }
            }
            QuantumLeap.Version()
        })
        .sheet(isPresented: $showCaptureSetup) {
            FirstLaunchView(flow: .captureSetup, enabledHosts: client.enabledCaptureHosts,
                            startCapture: { try await client.startCapture() })
                .presentationDetents([.large])
                .modifier(CaptureSetupSheetSizing())
                .pendingErrorAlert(.sheet)
        }
        .sheet(isPresented: $showDataUse) {
            NavigationStack {
                DataUseDetailsView(showsWithdrawal: true)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { showDataUse = false }
                                .keyboardShortcut(.cancelAction)
                        }
                    }
            }
            .presentationDetents([.large])
            .modifier(CaptureSetupSheetSizing())
        }
        .fullScreenCover(isPresented: $showPlugins) { PluginsView().pendingErrorAlert(.sheet) }
        .navigationTitle(Text("TITLE_SETTINGS"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var supportSection: some View {
        Section {
            Button {
                if let url = Self.writeReviewURL {
                    openURL(url)
                }
            } label: {
                SettingsRowLabel("Rate This App", symbol: "pencil", color: .green, accessory: .externalLink)
            }
            .foregroundStyle(.primary)
            .accessibilityAddTraits(.isLink)
            Button {
                guard CaptureAuthorization.isGranted else { return }
                showCaptureSetup = true
            } label: {
                SettingsRowLabel("Capture Setup", symbol: "lightbulb.fill", color: .yellow, accessory: .disclosure)
            }
            .foregroundStyle(.primary)
            .accessibilityIdentifier("settings.captureSetup")
            NavigationLink {
                ContactView()
            } label: {
                Label(systemName: "questionmark", color: .brown, title: { Text("Contact Us") })
            }
        } header: {
            Text("Support")
        }
    }
}

/// A row that is not a `NavigationLink`, so it draws its own trailing indicator.
private struct SettingsRowLabel: View {
    enum Accessory: String {
        case disclosure = "chevron.right"
        case externalLink = "arrow.up.right"
    }

    private let title: LocalizedStringKey
    private let symbol: String
    private let color: Color
    private let accessory: Accessory

    init(_ title: LocalizedStringKey, symbol: String, color: Color, accessory: Accessory) {
        self.title = title
        self.symbol = symbol
        self.color = color
        self.accessory = accessory
    }

    var body: some View {
        HStack {
            Label(systemName: symbol, color: color, title: { Text(title) })
            Spacer()
            Image(systemName: accessory.rawValue)
                .foregroundStyle(.tertiary)
                .font(.footnote.weight(.semibold))
                .accessibilityHidden(true)
        }
    }
}

private struct ContactView: View {
    private struct Page: Identifiable {
        let url: URL
        var id: URL {
            url
        }
    }

    @State private var page: Page?

    var body: some View {
        Form {
            Section {
                link("https://qleap.jp/support/bug_report", "ant.fill", "Report a Bug")
                link("https://qleap.jp/support/feature_request", "plus.bubble.fill", "Feature Request")
                link("https://qleap.jp/support/suggestion", "sparkles", "Suggestion")
            }
        }
        .navigationTitle(Text("Contact Us"))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $page) { page in
            ContactSafariView(url: page.url)
        }
    }

    private func link(_ url: String, _ symbol: String, _ title: LocalizedStringKey) -> some View {
        Button {
            page = Page(url: URL(string: url)!)
        } label: {
            SettingsRowLabel(title, symbol: symbol, color: .red, accessory: .disclosure)
        }
        .foregroundStyle(.primary)
        .accessibilityAddTraits(.isLink)
    }
}

private struct ContactSafariView: UIViewControllerRepresentable {
    @Environment(\.dismiss) private var dismiss
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator { dismiss() }
    }

    func makeUIViewController(context: Context) -> SFSafariViewController {
        let controller = SFSafariViewController(url: url)
        controller.delegate = context.coordinator
        controller.dismissButtonStyle = .done
        controller.preferredBarTintColor = .systemBackground
        controller.preferredControlTintColor = .tintColor
        return controller
    }

    func updateUIViewController(_ controller: SFSafariViewController, context: Context) {}

    final class Coordinator: NSObject, SFSafariViewControllerDelegate {
        private let onFinish: () -> Void

        init(onFinish: @escaping () -> Void) {
            self.onFinish = onFinish
        }

        func safariViewControllerDidFinish(_ controller: SFSafariViewController) {
            onFinish()
        }
    }
}

private final class SetupPresentationReference {
    weak var controller: UIPresentationController?
    var didResize = false
}

@available(iOS 18, *)
private struct CaptureSetupPresentationSizing: PresentationSizing {
    /// Size computed by Introspect from the current window; `nil` keeps the native form sizing.
    let requestedSize: CGSize?

    func proposedSize(for root: PresentationSizingRoot, context: PresentationSizingContext) -> ProposedViewSize {
        guard let requestedSize else {
            return FormPresentationSizing.form.proposedSize(for: root, context: context)
        }
        return ProposedViewSize(width: requestedSize.width, height: requestedSize.height)
    }
}

/// Also used by the empty Home screen, which presents the same setup flow.
struct CaptureSetupSheetSizing: ViewModifier {
    @State private var presentation = SetupPresentationReference()
    @State private var requestedSize: CGSize?

    func body(content: Content) -> some View {
        sizedPresentation(content)
            .background {
                GeometryReader { geometry in
                    Color.clear.onChange(of: geometry.size) {
                        if let controller = presentation.controller {
                            resize(controller)
                        }
                    }
                }
            }
            .introspect(.sheet, on: .iOS(.v17, .v18, .v26, .v27)) { (controller: UIPresentationController) in
                if presentation.controller !== controller {
                    presentation.didResize = false
                }
                presentation.controller = controller
                resize(controller)
            }
    }

    @ViewBuilder
    private func sizedPresentation(_ content: Content) -> some View {
        if #available(iOS 18, *) {
            content.presentationSizing(CaptureSetupPresentationSizing(requestedSize: requestedSize))
        } else {
            content
        }
    }

    /// Queued on main so state never changes during the Introspect/layout pass; a closed or replaced sheet is ignored.
    private func request(_ size: CGSize?, for controller: UIPresentationController) {
        guard requestedSize != size else { return }
        DispatchQueue.main.async { [weak controller] in
            guard let controller, presentation.controller === controller else { return }
            let currentSize = targetSize(for: controller)
            guard requestedSize != currentSize else { return }
            requestedSize = currentSize
        }
    }

    private func targetSize(for controller: UIPresentationController) -> CGSize? {
        let window = controller.presentingViewController.view.window
        let sizeClass = window?.traitCollection.horizontalSizeClass ?? controller.traitCollection.horizontalSizeClass
        let bounds = window?.bounds ?? controller.containerView?.bounds ?? .zero
        guard sizeClass == .regular, bounds.width > 48, bounds.height > 80 else { return nil }
        return CGSize(width: min(620, bounds.width - 48), height: min(900, bounds.height - 80))
    }

    private func resize(_ controller: UIPresentationController) {
        let identifier = UISheetPresentationController.Detent.Identifier("captureSetup")
        let window = controller.presentingViewController.view.window
        // An iPad form sheet can itself be compact even in a regular-width window.
        let sizeClass = window?.traitCollection.horizontalSizeClass
            ?? controller.traitCollection.horizontalSizeClass
        guard sizeClass == .regular else {
            request(nil, for: controller)
            if #available(iOS 18, *) {
                return
            }
            if presentation.didResize {
                controller.presentedViewController.preferredContentSize = .zero
                if let sheet = controller as? UISheetPresentationController,
                   sheet.detents.map(\.identifier) == [identifier]
                {
                    sheet.detents = [.large()]
                }
                presentation.didResize = false
            }
            return
        }
        guard let size = targetSize(for: controller) else {
            request(nil, for: controller)
            return
        }
        request(size, for: controller)
        // SwiftUI owns the presentation size on modern iOS. UIKit writes here would
        // compete with its layout; Introspect still supplies the window-based target.
        if #available(iOS 18, *) {
            return
        }
        if controller.presentedViewController.preferredContentSize != size {
            controller.presentedViewController.preferredContentSize = size
        }
        presentation.didResize = true
        if let sheet = controller as? UISheetPresentationController,
           sheet.detents.map(\.identifier) != [identifier]
        {
            sheet.detents = [.custom(identifier: identifier) { context in
                min(900, context.maximumDetentValue)
            }]
        }
    }
}

#Preview {
    ContentView()
        .environmentIsFirstLaunch()
        .environmentObject(Tuberose.default)
}

private struct InlineRepositoryLicenseViewStyle: LicenseViewStyle {
    @MainActor
    func makeBody(configuration: Configuration) -> some View {
        WithRepositoryAnchorLinkLicenseViewStyle()
            .makeBody(configuration: configuration)
            .navigationBarTitleDisplayMode(.inline)
    }
}
