import SwiftUI

/// Shown instead of the app when the history store cannot be opened.
struct StorageRecoveryView: View {
    let storage: HistoryStorage
    @State private var isConfirmingReset = false
    @State private var isCaptureStillActive = false

    var body: some View {
        ContentUnavailableView {
            Label("STORAGE_UNAVAILABLE_TITLE", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text(verbatim: storage.failure ?? "")
        } actions: {
            Button("Retry") { storage.retry() }
                .buttonStyle(.borderedProminent)
                .disabled(!storage.canRetry)
                .accessibilityIdentifier("storage.retry")
            Button("Reset History", role: .destructive) { isConfirmingReset = true }
                .disabled(!storage.canReset)
                .accessibilityIdentifier("storage.reset")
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

    private func reset() {
        Task {
            isCaptureStillActive = await storage.reset() == .captureStillActive
        }
    }
}
