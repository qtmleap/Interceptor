import SwiftUI

/// Shown instead of the app when the history store cannot be opened.
struct StorageRecoveryView: View {
    let storage: HistoryStorage
    @EnvironmentObject private var client: Tuberose
    @State private var isConfirmingTokenDeletion = false
    @State private var tokenDeletionError: String?
    @State private var toast: FeedbackToast?
    @State private var isConfirmingReset = false
    @State private var isCaptureStillActive = false

    var body: some View {
        ContentUnavailableView {
            Label("STORAGE_UNAVAILABLE_TITLE", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text(verbatim: storage.failure ?? "")
        } actions: {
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
            // Tokens are kept apart from the history, so they can be erased even while it cannot be opened.
            deleteTokensButton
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
        .confirmationDialog("Reset History?", isPresented: $isConfirmingReset, titleVisibility: .visible) {
            Button("Reset History", role: .destructive, action: reset)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("RESET_HISTORY_CONFIRMATION")
        }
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
            .alert("Unable to Delete", isPresented: Binding(get: { tokenDeletionError != nil }, set: { if !$0 { tokenDeletionError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(verbatim: tokenDeletionError ?? "")
            }
    }

    private func deleteTokens() {
        do {
            try client.clearAllStoredTokens()
            toast = FeedbackToast("Saved Tokens Deleted")
        } catch {
            tokenDeletionError = error.localizedDescription
        }
    }

    private func reset() {
        Task {
            isCaptureStillActive = await storage.reset() == .captureStillActive
        }
    }
}
