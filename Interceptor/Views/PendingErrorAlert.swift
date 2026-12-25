//
//  PendingErrorAlert.swift
//  Interceptor
//
//  Failures of work that outlives its screen, shown until acknowledged.
//

import SwiftUI

/// A screen that can present them. An alert cannot be shown from underneath a sheet, so only the topmost does.
struct PendingErrorSurface: Equatable {
    enum Level: Int {
        case root, sheet
    }

    let id: UUID
    let level: Level
}

extension Tuberose {
    /// A sheet wins over a root, even one that appeared later; among equals, the latest does.
    var presentingErrorSurface: UUID? {
        (errorSurfaces.last { $0.level == .sheet } ?? errorSurfaces.last)?.id
    }

    var hasPendingError: Bool {
        pendingWithdrawalError != nil || pendingDataErasureError != nil
    }

    /// Acknowledges the failure on display: a withdrawal's first, then a deletion's.
    func acknowledgePendingError() {
        if pendingWithdrawalError != nil {
            pendingWithdrawalError = nil
        } else {
            acknowledgeDataErasureError()
        }
    }

    func acknowledgeDataErasureError() {
        pendingDataErasureError = nil
    }
}

private struct PendingErrorAlert: ViewModifier {
    let level: PendingErrorSurface.Level
    @EnvironmentObject private var client: Tuberose
    @State private var id = UUID()
    /// Goes down with the button, so that the next failure is presented anew.
    @State private var isAcknowledging = false

    private var title: LocalizedStringKey {
        client.pendingWithdrawalError != nil ? "Consent Withdrawn" : "Unable to Delete"
    }

    private var isPresented: Binding<Bool> {
        // Only the button acknowledges: SwiftUI also writes `false` when the screen underneath is torn down.
        Binding(get: { !isAcknowledging && client.hasPendingError && client.presentingErrorSurface == id }, set: { _ in })
    }

    func body(content: Content) -> some View {
        content
            .onAppear { client.errorSurfaces.append(PendingErrorSurface(id: id, level: level)) }
            .onDisappear { client.errorSurfaces.removeAll { $0.id == id } }
            .alert(title, isPresented: isPresented) {
                Button("OK", role: .cancel, action: acknowledge)
            } message: {
                Text(verbatim: client.pendingWithdrawalError ?? client.pendingDataErasureError ?? "")
            }
    }

    private func acknowledge() {
        isAcknowledging = true
        client.acknowledgePendingError()
        Task {
            // The alert has to be gone before another one can be presented.
            try? await Task.sleep(for: .milliseconds(500))
            isAcknowledging = false
        }
    }
}

extension View {
    func pendingErrorAlert(_ level: PendingErrorSurface.Level) -> some View {
        modifier(PendingErrorAlert(level: level))
    }
}
