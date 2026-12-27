//
//  VPNSetting.swift
//  Interceptor
//
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import Mudmouth
import QuantumLeap
import SwiftUI
@_spi(Advanced) import SwiftUIIntrospect

struct VPNSetting: View {
    @EnvironmentObject private var client: Tuberose
    @AppStorage(CaptureAuthorization.key, store: CaptureAuthorization.defaults) private var consentVersion = 0
    @State private var connectionError: String?
    @State private var connectionErrorKind = ConnectionErrorKind.start
    @State private var showCaptureSetup = false

    var body: some View {
        // Read here so the view observes the status.
        let isRunning = client.isCaptureRunning
        Section(content: {
            Label(systemName: "wifi", color: .blue, title: {
                Toggle(isOn: Binding(get: { isRunning }, set: { enabled in
                    Task {
                        do {
                            try await client.updateCapture(enabled: enabled)
                        } catch is CancellationError {
                            // Called off by a withdrawal of consent, which is nothing to report.
                        } catch {
                            connectionErrorKind = enabled ? ConnectionErrorKind(startFailure: error) : .stop
                            connectionError = error.localizedDescription
                            // Shown here, so Home does not repeat it.
                            client.lastConnectionError = nil
                        }
                    }
                }), label: {
                    Text("LABEL_VPN_IS_CONNECTED")
                })
                .disabled(client.isCaptureControlDisabled)
            })
            // On a row, not the section, which would present it once per row.
            .sheet(isPresented: $showCaptureSetup) {
                FirstLaunchView(flow: .captureSetup, enabledHosts: client.enabledCaptureHosts,
                                startCapture: { try await client.startCapture() })
                    .tint(Color(uiColor: .systemBlue))
                    .presentationDetents([.large])
                    .modifier(CaptureSetupSheetSizing())
                    .pendingErrorAlert(.sheet)
            }
            Label(systemName: "autostartstop", color: .blue, title: {
                Toggle(isOn: client.$activateOnForeground, label: {
                    Text("LABEL_ACTIVATE_ON_FOREGROUND")
                })
            })
        }, header: {
            Text("TITLE_VPN_SETTINGS")
        })
        .disabled(consentVersion != CaptureAuthorization.version)
        .onChange(of: consentVersion) {
            if !CaptureAuthorization.isGranted {
                client.activateOnForeground = false
                client.stopVPNTunnel()
            }
        }
        .alert(connectionErrorKind.title, isPresented: Binding(get: { connectionError != nil }, set: { if !$0 { connectionError = nil } })) {
            if connectionErrorKind == .startNeedsSetup {
                Button("Set Up Capture") { showCaptureSetup = true }
            }
            Button("OK", role: .cancel) { connectionError = nil }
        } message: { Text(connectionError ?? "") }
    }
}

#Preview {
    NavigationView(content: {
        Form(content: {
            QuantumLeap.VPNSettingList()
            QuantumLeap.Certificate()
            QuantumLeap.ServiceList()
//            QuantumLeap.ServerList()
//            QuantumLeap.ServerList()
        })
    })
    .environment(Tuberose.default.mudmouth)
    .environment(\.colorScheme, .dark)
    .environmentObject(Tuberose.default)
    .introspect(.navigationSplitView, on: .iOS(.v17...), customize: { controller in
        controller.preferredDisplayMode = .oneBesideSecondary
        controller.preferredSplitBehavior = .displace
        controller.presentsWithGesture = false
    })
}
