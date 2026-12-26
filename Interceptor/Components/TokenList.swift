//
//  TokenList.swift
//  Interceptor
//
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import Mudmouth
import QuantumLeap
import SwiftUI
@_spi(Advanced) import SwiftUIIntrospect

struct ServiceTokenLink: View {
    var body: some View {
        NavigationLink(destination: {
            ServiceTokenList()
        }, label: {
            Label(systemName: "lock.shield.fill", color: .teal, title: {
                Text("LABEL_SERVICE_TOKENS")
            })
        })
    }
}

/// The saved tokens. One that could not be refreshed stays listed, and an empty list is only shown as such after a
/// refresh that did not fail.
private struct ServiceTokenList: View {
    @EnvironmentObject private var client: Tuberose

    var body: some View {
        Form(content: {
            // With no tokens, the overlay says it instead.
            if client.tokenRefreshError != nil, !client.tokens.isEmpty {
                HStack {
                    Label("Unable to Refresh Tokens", systemImage: "exclamationmark.triangle")
                    Spacer(minLength: 8)
                    Button("Retry", action: retry)
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("tokens.retry")
                }
            }
            Section(content: {
                ForEach(client.tokens, content: { token in
                    NavigationLink(destination: {
                        ServiceTokenView(token: token)
                    }, label: {
                        Text(token.host)
                            .lineLimit(1)
                    })
                })
            }, header: {
                if !client.tokens.isEmpty {
                    Text("HEADER_SERVICE_TOKENS")
                }
            })
        })
        .overlay {
            if client.tokens.isEmpty {
                if let error = client.tokenRefreshError {
                    LoadFailureView(title: "Unable to Refresh Tokens", message: error, retry: retry)
                } else {
                    ContentUnavailableView("EMPTY_TOKENS_TITLE", systemImage: "key.horizontal",
                                           description: Text("EMPTY_TOKENS_DESCRIPTION"))
                }
            }
        }
        .navigationTitle(Text("TITLE_SERVICE_TOKENS"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func retry() {
        client.scheduleTokenRefresh()
    }
}

struct ServiceTokenView: View {
    @EnvironmentObject private var client: Tuberose
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var isTokenVisible = false
    @State private var isDeletePresented = false
    @State private var deletionError: String?
    @State private var toast: FeedbackToast?
    let token: AccessToken

    private func copyToken() {
        // The token grants account access: keep it off Universal Clipboard and let it expire.
        UIPasteboard.general.setItems(
            [[UIPasteboard.typeAutomatic: token.accessToken]],
            options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)],
        )
        toast = FeedbackToast("Copied")
    }

    private func deleteToken() {
        Task {
            do {
                try await client.deleteToken(forHost: token.host)
                dismiss()
            } catch {
                deletionError = error.localizedDescription
            }
        }
    }

    var body: some View {
        Form(content: {
            Section(content: {
                Button(action: copyToken, label: {
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 8) {
                            if isTokenVisible {
                                Text(token.accessToken)
                                    .fixedSize(horizontal: false, vertical: true)
                            } else {
                                Text("LABEL_TOKEN_HIDDEN")
                                    .foregroundStyle(.secondary)
                            }
                            Text("LABEL_TOKEN_COPY_HINT")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Image(systemName: "doc.on.doc")
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                })
                .buttonStyle(.plain)
                .foregroundStyle(.primary)
                .contextMenu {
                    Button(action: copyToken, label: {
                        Text("LABEL_COPY_TOKEN")
                    })
                    Button(action: { isTokenVisible.toggle() }, label: {
                        Text(isTokenVisible ? "LABEL_HIDE_TOKEN" : "LABEL_SHOW_TOKEN")
                    })
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text("LABEL_COPY_TOKEN"))
                .accessibilityIdentifier("access-token-copy")
                .accessibilityValue(isTokenVisible ? Text(verbatim: token.accessToken) : Text("LABEL_TOKEN_HIDDEN"))
                .accessibilityHint(Text("LABEL_TOKEN_COPY_ACCESSIBILITY_HINT"))
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(named: Text(isTokenVisible ? "LABEL_HIDE_TOKEN" : "LABEL_SHOW_TOKEN")) {
                    isTokenVisible.toggle()
                }
            }, header: {
                Text("HEADER_ACCESS_TOKEN")
            }, footer: {
                Text("FOOTER_ACCESS_TOKEN")
            })
            Section(content: {
                LabeledContent(NSLocalizedString("LABEL_TOKEN_PAYLOAD_MEMBERSHIP", bundle: .main, comment: ""), content: {
                    Text(token.gtoken.payload.membership.active ? "ENABLED" : "DISABLED")
                })
                LabeledContent(NSLocalizedString("LABEL_TOKEN_PAYLOAD_IS_CHILD_RESTRICTED", bundle: .main, comment: ""), content: {
                    Text(token.gtoken.payload.isChildRestricted ? "ENABLED" : "DISABLED")
                })
                LabeledContent(NSLocalizedString("LABEL_TOKEN_PAYLOAD_AUD", comment: ""), content: {
                    Text(token.gtoken.payload.aud)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                })
                LabeledContent(NSLocalizedString("LABEL_TOKEN_PAYLOAD_EXP", comment: ""), content: {
                    Text(Date(timeIntervalSince1970: TimeInterval(token.gtoken.payload.exp)).formatted())
                        .lineLimit(1)
                })
                LabeledContent(NSLocalizedString("LABEL_TOKEN_PAYLOAD_IAT", comment: ""), content: {
                    Text(Date(timeIntervalSince1970: TimeInterval(token.gtoken.payload.iat)).formatted())
                        .lineLimit(1)
                })
                LabeledContent(NSLocalizedString("LABEL_TOKEN_PAYLOAD_ISS", comment: ""), content: {
                    Text(token.gtoken.payload.iss)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                })
                LabeledContent(NSLocalizedString("LABEL_TOKEN_PAYLOAD_JTI", comment: ""), content: {
                    Text(token.gtoken.payload.jti.uuidString)
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                })
                LabeledContent(NSLocalizedString("LABEL_TOKEN_PAYLOAD_SUB", comment: ""), content: {
                    Text(token.gtoken.payload.sub, format: .number)
                        .lineLimit(1)
                })
            }, header: {
                Text("HEADER_GAME_WEB_TOKEN")
            }, footer: {
                Text("FOOTER_GAME_WEB_TOKEN")
            })
            Button(action: {
                UIApplication.shared.open(token.url)
            }, label: {
                Text("LABEL_OPEN_APP")
            })
            deleteSection
        })
        .feedbackToast($toast)
        .onDisappear {
            isTokenVisible = false
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                isTokenVisible = false
            }
        }
        .monospacedDigit()
        .navigationTitle(Text(token.host))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var deleteSection: some View {
        Section {
            Button("Delete Token", role: .destructive) { isDeletePresented = true }
                .accessibilityIdentifier("access-token-delete")
                .confirmationDialog("Delete Token?", isPresented: $isDeletePresented, titleVisibility: .visible) {
                    Button("Delete", role: .destructive, action: deleteToken)
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("DELETE_TOKEN_CONFIRMATION")
                }
                .alert("Unable to Delete", isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(verbatim: deletionError ?? "")
                }
        }
    }
}

/// Short-lived feedback that floats above the content without changing its layout.
struct FeedbackToast: Equatable {
    /// Makes repeated messages distinct, so each one restarts the timer.
    private let id = UUID()
    let message: LocalizedStringResource
    let systemImage: String

    init(_ message: LocalizedStringResource, systemImage: String = "checkmark.circle.fill") {
        self.message = message
        self.systemImage = systemImage
    }
}

extension View {
    func feedbackToast(_ toast: Binding<FeedbackToast?>) -> some View {
        modifier(FeedbackToastModifier(toast: toast))
    }
}

private struct FeedbackToastModifier: ViewModifier {
    @Binding var toast: FeedbackToast?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .bottom) {
                if let toast {
                    Label { Text(toast.message) } icon: { Image(systemName: toast.systemImage) }
                        .font(.subheadline)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(.regularMaterial, in: Capsule())
                        .padding()
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .animation(.default, value: toast)
            .task(id: toast) {
                guard let toast else { return }
                AccessibilityNotification.Announcement(String(localized: toast.message)).post()
                do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
                guard !Task.isCancelled, self.toast == toast else { return }
                self.toast = nil
            }
    }
}

#Preview {
    NavigationView(content: {
        Form(content: {
            QuantumLeap.VPNSettingList()
            QuantumLeap.Certificate()
            QuantumLeap.ServiceList()
        })
    })
    .environmentObject(Tuberose.default)
    .environment(Tuberose.default.mudmouth)
    .introspect(.navigationSplitView, on: .iOS(.v17...), customize: { controller in
        controller.preferredDisplayMode = .oneBesideSecondary
        controller.preferredSplitBehavior = .displace
        controller.presentsWithGesture = false
    })
}
