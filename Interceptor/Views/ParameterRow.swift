//
//  ParameterRow.swift
//  Interceptor
//
//  Copyright © 2026 QuantumLeap. All rights reserved.
//

import SwiftUI

/// One captured header, query item or cookie. Credentials stay masked until revealed, and leave the app only through
/// an expiring, local-only pasteboard item, so system text selection is never offered for them.
struct ParameterRow: View {
    private static let sensitiveKeys: Set<String> = [
        "authorization", "cookie", "set-cookie", "x-gamewebtoken", "_gtoken", "iksm_session", "super_smash_session",
        "x-api-key", "proxy-authorization",
    ]
    static let mask = "••••••••••••"

    static func isSensitive(key: String) -> Bool {
        sensitiveKeys.contains(key.lowercased())
    }

    let key: String
    let value: String
    /// Masks the value regardless of its key, for the cookie sections split out of `Cookie` and `Set-Cookie`.
    var alwaysSensitive = false
    let onCopy: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var isRevealed = false

    var body: some View {
        if alwaysSensitive || Self.isSensitive(key: key) {
            sensitiveRow
        } else {
            VStack(alignment: .leading) {
                Text(key)
                valueText(value)
                    .textSelection(.enabled)
            }
        }
    }

    private var sensitiveRow: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(key)
                valueText(isRevealed ? value : Self.mask)
                    .accessibilityLabel(isRevealed ? Text(verbatim: value) : Text("LABEL_TOKEN_HIDDEN"))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button { isRevealed.toggle() } label: {
                Image(systemName: isRevealed ? "eye.slash" : "eye")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(Text(isRevealed ? "Hide Value" : "Show Value"))
            Button(action: copy) {
                Image(systemName: "doc.on.doc")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .accessibilityLabel(Text("Copy Value"))
        }
        // Keeps the two buttons independent instead of the whole list row triggering both.
        .buttonStyle(.borderless)
        .onChange(of: value) { isRevealed = false }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                isRevealed = false
            }
        }
        .onDisappear { isRevealed = false }
    }

    private func valueText(_ text: String) -> some View {
        Text(verbatim: text)
            .foregroundStyle(.secondary)
            .font(.footnote)
    }

    private func copy() {
        UIPasteboard.general.setItems(
            [[UIPasteboard.typeAutomatic: value]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)],
        )
        onCopy()
    }
}
