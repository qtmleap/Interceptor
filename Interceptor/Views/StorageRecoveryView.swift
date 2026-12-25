import Mudmouth
import SwiftUI

/// Shown instead of the app when the history store cannot be opened. What is kept apart from that store can still be
/// erased, and consent can still be withdrawn.
struct StorageRecoveryView: View {
    /// What one action could not do.
    private struct Report {
        let title: LocalizedStringKey
        let message: String
    }

    let storage: HistoryStorage
    let cancelAutomation: @MainActor () -> Void
    @EnvironmentObject private var client: Tuberose
    @State private var isConfirmingTokenDeletion = false
    @State private var isConfirmingDiagnosticsDeletion = false
    @State private var isConfirmingWithdrawal = false
    @State private var isWithdrawing = false
    @State private var report: Report?
    @State private var toast: FeedbackToast?
    @State private var isConfirmingReset = false
    @State private var isCaptureStillActive = false

    var body: some View {
        // Scrolls when the actions do not fit, as with large text.
        GeometryReader { geometry in
            ScrollView {
                content
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .feedbackToast($toast)
        .alert(client.connectionErrorKind.title, isPresented: Binding(
            get: { client.lastConnectionError != nil },
            set: { if !$0 { client.lastConnectionError = nil } },
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: client.lastConnectionError ?? "")
        }
        .alert("STORAGE_RESET_CAPTURE_ACTIVE", isPresented: $isCaptureStillActive) {
            Button("OK", role: .cancel) {}
        }
        .alert(report?.title ?? "Unable to Delete", isPresented: Binding(get: { report != nil }, set: { if !$0 { report = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: report?.message ?? "")
        }
        .confirmationDialog("Reset History?", isPresented: $isConfirmingReset, titleVisibility: .visible) {
            Button("Reset History", role: .destructive, action: reset)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("RESET_HISTORY_CONFIRMATION")
        }
    }

    private var content: some View {
        ContentUnavailableView {
            Label("STORAGE_UNAVAILABLE_TITLE", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text(verbatim: storage.failure ?? "")
        } actions: {
            recoveryActions
            // Tokens, diagnostics and consent are kept apart from the history, so they work while it cannot be opened.
            deleteTokensButton
            deleteDiagnosticsButton
            withdrawConsentButton
        }
    }

    @ViewBuilder
    private var recoveryActions: some View {
        if storage.state == .resetting || storage.state == .retrying {
            ProgressView()
                .accessibilityIdentifier("storage.progress")
        }
        // Offered for as long as the tunnel is up, including while it is still connecting.
        if client.isCaptureRunning {
            Button("Stop Capture") { Task { await client.stopCaptureDuringRecovery() } }
                .disabled(client.isUpdatingConnection)
                .accessibilityIdentifier("storage.stopCapture")
        }
        Button("Retry") { storage.retry() }
            .buttonStyle(.borderedProminent)
            .disabled(!storage.canRetry)
            .accessibilityIdentifier("storage.retry")
        Button("Reset History", role: .destructive) { isConfirmingReset = true }
            .disabled(!storage.canReset)
            .accessibilityIdentifier("storage.reset")
    }

    private var deleteTokensButton: some View {
        Button("Delete Saved Tokens", role: .destructive) { isConfirmingTokenDeletion = true }
            .accessibilityIdentifier("storage.deleteTokens")
            .confirmationDialog("Delete Saved Tokens?", isPresented: $isConfirmingTokenDeletion, titleVisibility: .visible) {
                Button("Delete", role: .destructive, action: deleteTokens)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("DELETE_SAVED_TOKENS_CONFIRMATION")
            }
    }

    private var deleteDiagnosticsButton: some View {
        Button("Delete Plugin Diagnostics", role: .destructive) { isConfirmingDiagnosticsDeletion = true }
            .accessibilityIdentifier("storage.deleteDiagnostics")
            .confirmationDialog("Delete Plugin Diagnostics?", isPresented: $isConfirmingDiagnosticsDeletion,
                                titleVisibility: .visible)
            {
                Button("Delete", role: .destructive, action: deleteDiagnostics)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("DELETE_PLUGIN_DIAGNOSTICS_CONFIRMATION")
            }
    }

    private var withdrawConsentButton: some View {
        Button("Withdraw Consent", role: .destructive) { isConfirmingWithdrawal = true }
            .disabled(isWithdrawing)
            .accessibilityIdentifier("storage.withdrawConsent")
            .confirmationDialog("Withdraw Consent?", isPresented: $isConfirmingWithdrawal, titleVisibility: .visible) {
                Button("Withdraw Consent", role: .destructive, action: withdrawConsent)
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("CONSENT_WITHDRAW_CONFIRMATION")
            }
    }

    private func deleteTokens() {
        do {
            try client.clearAllStoredTokens()
            toast = FeedbackToast("Saved Tokens Deleted")
        } catch {
            report = Report(title: "Unable to Delete", message: line(DataErasureFailure.Part.tokens.title, error))
        }
    }

    private func deleteDiagnostics() {
        do {
            try client.diagnostics.clear()
            toast = FeedbackToast("Plugin Diagnostics Deleted")
        } catch {
            report = Report(title: "Unable to Delete", message: line(DataErasureFailure.Part.diagnostics.title, error))
        }
    }

    private func withdrawConsent() {
        isWithdrawing = true
        Task {
            defer { isWithdrawing = false }
            let result = await client.withdrawCaptureConsentAndWait(cancelAutomation: cancelAutomation)
            guard !result.isComplete else {
                toast = FeedbackToast("Consent Withdrawn")
                return
            }
            let lines = [
                result.captureStopError.map { line(String(localized: "Unable to Stop Capture"), $0) },
                result.diagnosticsError.map { line(DataErasureFailure.Part.diagnostics.title, $0) },
            ]
            report = Report(title: "Consent Withdrawn", message: lines.compactMap(\.self).joined(separator: "\n"))
        }
    }

    private func reset() {
        Task {
            let result = await storage.reset()
            isCaptureStillActive = result == .captureStillActive
            if result == .failed {
                let message = "\(DataErasureFailure.Part.history.title): \(storage.failure ?? "")"
                report = Report(title: "Unable to Delete", message: message)
            }
        }
    }

    private func line(_ category: String, _ error: any Error) -> String {
        "\(category): \(error.localizedDescription)"
    }
}
