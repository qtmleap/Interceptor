//
//  HomeView.swift
//  Interceptor
//
//  Created by devonly on 2025/08/16.
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import CoreData
import Mudmouth
import SwiftData
import SwiftUI
import SwiftyLogger

struct HomeView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var client: Tuberose
    @Query(sort: \RecordGroup.host, order: .forward) private var groups: [RecordGroup]
    @State private var isPresented: Bool = false
    @State private var showCaptureSetup = false
    @State private var deletionError: String?
    @State private var recordingError: String?
    @State private var showRecordingError = false
    /// Hidden on this screen only; the tunnel's report stays until it records an exchange again.
    @State private var acknowledgedRecordingError: String?

    var body: some View {
        List(content: {
            ForEach(groups, content: { group in
                NavigationLink(destination: {
                    RecordsView(host: group.host)
                }, label: {
                    HStack(content: {
                        Label(title: {
                            HStack(content: {
                                Text(group.host)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Spacer()
                                Text(group.records.count, format: .number)
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            })
                        }, icon: {
                            Image(systemName: "folder.fill")
                        })
                    })
                })
                .isDetailLink(false)
            })
        })
        .listStyle(.plain)
        .overlay {
            if groups.isEmpty {
                emptyState
            }
        }
        .sheet(isPresented: $showCaptureSetup) {
            FirstLaunchView(flow: .captureSetup, enabledHosts: client.enabledCaptureHosts,
                            startCapture: { try await client.startCapture() })
                .tint(Color(uiColor: .systemBlue))
                .presentationDetents([.large])
                .modifier(CaptureSetupSheetSizing())
        }
        .alert("Unable to Delete", isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: deletionError ?? "")
        }
        .alert("Unable to Start Capture", isPresented: Binding(
            get: { client.lastConnectionError != nil },
            set: { if !$0 { client.lastConnectionError = nil } },
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: client.lastConnectionError ?? "")
        }
        .onAppear(perform: reloadRecordingError)
        .onChange(of: scenePhase) { reloadRecordingError() }
        .onChange(of: client.vpnStatus) { reloadRecordingError() }
        .navigationTitle(Text("TITLE_HOME"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(content: {
            ToolbarItem(placement: .topBarLeading, content: {
                Button(action: {
                    isPresented.toggle()
                }, label: {
                    Image(systemName: "trash.fill")
                })
                .accessibilityLabel(Text("LABEL_CLEAR_REQUESTS"))
                .disabled(groups.isEmpty)
                .confirmationDialog(NSLocalizedString("LABEL_CLEAR_REQUESTS", comment: ""), isPresented: $isPresented, titleVisibility: .visible, actions: {
                    Button(role: .destructive, action: {
                        // 全削除
                        clearHistory()
                    }, label: {
                        Text("LABEL_CLEAR")
                    })
                }, message: {
                    Text("LABEL_CLEAR_REQUESTS_DESC")
                })
            })
            ToolbarItem(placement: .topBarTrailing) {
                if let recordingError, recordingError != acknowledgedRecordingError {
                    recordingErrorButton
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                captureButton
            }
        })
    }

    private var captureButton: some View {
        Button {
            let enabled = !client.isConnected
            Task { await client.setCapture(enabled: enabled) }
        } label: {
            Label(LocalizedStringKey(client.isConnected ? "Stop Capture" : "Start Capture"),
                  systemImage: client.isConnected ? "stop.circle.fill" : "play.circle")
                .labelStyle(.titleAndIcon)
        }
        .disabled(client.isCaptureControlDisabled)
        .accessibilityIdentifier("home.capture")
    }

    private var recordingErrorButton: some View {
        Button {
            showRecordingError = true
        } label: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Color("StatusWarning"))
        }
        .accessibilityLabel(Text("Recording Problem"))
        .accessibilityIdentifier("home.recordingError")
        .confirmationDialog("Recording Problem", isPresented: $showRecordingError, titleVisibility: .visible) {
            // Only a restart can make the tunnel try again, so nothing is offered while it is not running.
            if client.isConnected {
                Button("Restart Capture", action: restartCapture)
            }
            Button("Dismiss") { acknowledgedRecordingError = recordingError }
        } message: {
            Text(recordingErrorMessage)
        }
    }

    /// Mudmouth reports a fixed category, never captured data.
    private var recordingErrorMessage: LocalizedStringKey {
        switch recordingError {
            case "store_unavailable": "RECORDING_ERROR_STORE_UNAVAILABLE"
            case "fetch_failed": "RECORDING_ERROR_FETCH_FAILED"
            default: "RECORDING_ERROR_SAVE_FAILED"
        }
    }

    private func reloadRecordingError() {
        recordingError = ProxyRecorder.lastRecordingError()
        // Once the tunnel recorded again, a later failure is news.
        if recordingError == nil { acknowledgedRecordingError = nil }
    }

    private func restartCapture() {
        acknowledgedRecordingError = recordingError
        Task { await client.restartCapture() }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("EMPTY_REQUESTS_TITLE", systemImage: "tray")
        } description: {
            Text("EMPTY_REQUESTS_DESCRIPTION")
        } actions: {
            Button("Set Up Capture") { showCaptureSetup = true }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("home.captureSetup")
        }
    }

    private func clearHistory() {
        Task {
            do {
                try await client.clearAllHistory(in: modelContext)
            } catch {
                SwiftyLogger.error("Failed to delete records: \(error)")
                deletionError = error.localizedDescription
            }
        }
    }
}

#Preview {
    HomeView()
        .environmentObject(Tuberose.default)
}
