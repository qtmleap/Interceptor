import SwiftUI

/// Shown instead of the app when the history store cannot be opened.
struct StorageRecoveryView: View {
    let storage: HistoryStorage
    @EnvironmentObject private var client: Tuberose
    @State private var isConfirmingReset = false
    @State private var isResetting = false
    @State private var isCaptureStillActive = false

    var body: some View {
        ContentUnavailableView {
            Label("STORAGE_UNAVAILABLE_TITLE", systemImage: "externaldrive.badge.exclamationmark")
        } description: {
            Text(verbatim: storage.failure ?? "")
        } actions: {
            Button("Retry") { storage.retry() }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("storage.retry")
            Button("Reset History", role: .destructive) { isConfirmingReset = true }
                .disabled(isResetting)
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

    /// The store may only be removed while the tunnel is stopped, and stopping is just a request.
    private func reset() {
        isResetting = true
        Task {
            defer { isResetting = false }
            client.stopVPNTunnel()
            var attempts = 0
            repeat {
                try? await Task.sleep(for: .milliseconds(500))
                attempts += 1
            } while client.isConnected && attempts < 20
            guard !client.isConnected else {
                isCaptureStillActive = true
                return
            }
            storage.reset()
        }
    }
}
