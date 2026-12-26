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

/// A failure waiting to be acknowledged. Every one raised has its own identity, even with the same message.
struct PendingError: Identifiable, Equatable {
    enum Source: Equatable {
        case withdrawal, dataErasure, tokenErasure, diagnosticsErasure
    }

    let id = UUID()
    let source: Source
    let message: String
}

extension Tuberose {
    /// Setting a message raises a new failure.
    var pendingDataErasureError: String? {
        get { pendingDataErasure?.message }
        set { pendingDataErasure = newValue.map { PendingError(source: .dataErasure, message: $0) } }
    }

    var pendingWithdrawalError: String? {
        get { pendingWithdrawal?.message }
        set { pendingWithdrawal = newValue.map { PendingError(source: .withdrawal, message: $0) } }
    }

    /// A sheet wins over a root, even one that appeared later; among equals, the latest does.
    var presentingErrorSurface: UUID? {
        (errorSurfaces.last { $0.level == .sheet } ?? errorSurfaces.last)?.id
    }

    /// The failure to present when none is on display: a withdrawal's first, then a deletion's, the full one before
    /// that of the tokens or the diagnostics alone.
    var nextPendingError: PendingError? {
        pendingWithdrawal ?? pendingDataErasure ?? pendingTokenErasure ?? pendingDiagnosticsErasure
    }

    /// Acknowledges that one failure only. One raised since is kept, so that it is shown too.
    func acknowledgePendingError(id: PendingError.ID) {
        if pendingWithdrawal?.id == id {
            pendingWithdrawal = nil
        } else if pendingDataErasure?.id == id {
            pendingDataErasure = nil
        } else if pendingTokenErasures.contains(where: { $0.id == id }) {
            pendingTokenErasures.removeAll { $0.id == id }
        } else if pendingDiagnosticsErasure?.id == id {
            pendingDiagnosticsErasure = nil
        }
    }
}

private struct PendingErrorAlert: ViewModifier {
    let level: PendingErrorSurface.Level
    @EnvironmentObject private var client: Tuberose
    @State private var id = UUID()
    /// The failure on display, kept until its button is pressed, so that a later one never takes its place under it.
    @State private var shown: PendingError?
    /// Goes down with the button, so that the next failure is presented anew.
    @State private var isAcknowledging = false

    /// What this screen should be showing now.
    private var candidate: PendingError? {
        guard !isAcknowledging, client.presentingErrorSurface == id, let next = client.nextPendingError else { return nil }
        return shown ?? next
    }

    private var title: LocalizedStringKey {
        shown?.source == .withdrawal ? "Consent Withdrawn" : "Unable to Delete"
    }

    private var isPresented: Binding<Bool> {
        // Only the button acknowledges: SwiftUI also writes `false` when the screen underneath is torn down.
        Binding(get: { shown != nil && candidate != nil }, set: { _ in })
    }

    func body(content: Content) -> some View {
        content
            .onAppear { client.errorSurfaces.append(PendingErrorSurface(id: id, level: level)) }
            .onDisappear { client.errorSurfaces.removeAll { $0.id == id } }
            .onChange(of: candidate?.id, initial: true) { shown = candidate }
            .alert(title, isPresented: isPresented, presenting: shown) { error in
                Button("OK", role: .cancel) { acknowledge(error) }
            } message: { error in
                Text(verbatim: error.message)
            }
    }

    private func acknowledge(_ error: PendingError) {
        isAcknowledging = true
        client.acknowledgePendingError(id: error.id)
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
