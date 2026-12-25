//
//  HomeView.swift
//  Interceptor
//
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
    /// A copy rather than a `@Query`, which does not see what the tunnel writes from its own process.
    @State private var hosts = LoadPhase<[HostSummary]>.loading
    @State private var attempt = 0
    /// Kept across reloads, so a log that cannot be read does not take away the hosts that only have failures.
    @State private var recentFailures = RecentFailuresState()
    /// Exchanges the tunnel had to drop and the user has not dismissed yet.
    @State private var droppedCount = 0
    @State private var toast: FeedbackToast?
    @State private var isPresented: Bool = false
    @State private var showCaptureSetup = false
    @State private var deletionError: String?
    @State private var showRecordingError = false
    /// Hidden on this screen only; the tunnel's report stays until it records an exchange again.
    @State private var acknowledgedRecordingError: String?

    /// What restarts the load from the beginning. A change of the history only queues another one.
    private struct ReloadTrigger: Equatable {
        let isActive: Bool
        let attempt: Int
    }

    var body: some View {
        List(content: {
            // With no hosts, the overlay says it instead.
            if recentFailures.error != nil, hosts.value?.isEmpty == false {
                RecentFailuresErrorRow { attempt += 1 }
            }
            ForEach(hosts.value ?? [], content: { group in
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
                                HostCounts(summary: group)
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
        .overlay { status }
        // Outside the list, so the empty state never covers it.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if droppedCount > 0 {
                DroppedExchangesBar(count: droppedCount) {
                    ProxyRecorder.acknowledgeDroppedExchanges()
                    droppedCount = ProxyRecorder.droppedExchangeSummary().count
                }
            }
        }
        .coalescedReload(revision: client.historyRevision,
                         restart: ReloadTrigger(isActive: scenePhase == .active, attempt: attempt))
        {
            await reload()
        }
        .refreshable {
            client.reloadRecordingError()
            await reload()
        }
        .feedbackToast($toast)
        .sheet(isPresented: $showCaptureSetup) {
            FirstLaunchView(flow: .captureSetup, enabledHosts: client.enabledCaptureHosts,
                            startCapture: { try await client.startCapture() })
                .tint(Color(uiColor: .systemBlue))
                .presentationDetents([.large])
                .modifier(CaptureSetupSheetSizing())
                .pendingErrorAlert(.sheet)
        }
        .alert("Unable to Delete", isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: deletionError ?? "")
        }
        .alert(client.connectionErrorKind.title, isPresented: Binding(
            get: { client.lastConnectionError != nil },
            set: { if !$0 { client.lastConnectionError = nil } },
        )) {
            if client.connectionErrorKind == .startNeedsSetup {
                Button("Set Up Capture") { showCaptureSetup = true }
            }
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: client.lastConnectionError ?? "")
        }
        .onAppear(perform: client.reloadRecordingError)
        .onChange(of: scenePhase) { client.reloadRecordingError() }
        .onChange(of: client.vpnStatus) { client.reloadRecordingError() }
        // Once the tunnel recorded again, a later failure is news.
        .onChange(of: client.recordingError, initial: true) {
            if client.recordingError == nil { acknowledgedRecordingError = nil }
        }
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
                .disabled(!canClearHistory)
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
                if let error = client.recordingError, error != acknowledgedRecordingError {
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
                Button("Restart Capture") { Task { await client.restartCapture() } }
            }
            Button("Dismiss") { acknowledgedRecordingError = client.recordingError }
        } message: {
            Text(recordingErrorMessage)
        }
    }

    /// Mudmouth reports a fixed category, never captured data.
    private var recordingErrorMessage: LocalizedStringKey {
        switch client.recordingError {
            case "store_unavailable": "RECORDING_ERROR_STORE_UNAVAILABLE"
            case "fetch_failed": "RECORDING_ERROR_FETCH_FAILED"
            case "recording_overloaded": "RECORDING_ERROR_OVERLOADED"
            case "retention_failed": "RECORDING_ERROR_RETENTION_FAILED"
            default: "RECORDING_ERROR_SAVE_FAILED"
        }
    }

    private var canClearHistory: Bool {
        switch hosts {
            case .loading: false
            case let .loaded(hosts): !hosts.isEmpty || recentFailures.error != nil
            // What cannot be read can still be deleted.
            case .failed: true
        }
    }

    @ViewBuilder
    private var status: some View {
        switch hosts {
            case .loading:
                EmptyView()
            case let .loaded(hosts):
                if hosts.isEmpty {
                    if let error = recentFailures.error {
                        LoadFailureView(title: "Unable to Load Recent Failures", error: error) { attempt += 1 }
                    } else {
                        emptyState
                    }
                }
            case let .failed(error):
                LoadFailureView(title: "Unable to Load History", error: error) {
                    hosts = .loading
                    attempt += 1
                }
        }
    }

    private func reload() async {
        // The trigger also fires on the way out of the foreground.
        guard scenePhase == .active else { return }
        droppedCount = ProxyRecorder.droppedExchangeSummary().count
        // Read apart from the history, so that a problem with one is not reported as one with the other.
        let readFailures = await RecentFailuresState.read(client.captureFailures)
        guard !Task.isCancelled else { return }
        recentFailures.resolve(readFailures)
        let (container, failures) = (modelContext.container, recentFailures.failures)
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                try HostSummary.load(in: container, failures: failures)
            }.value
            guard !Task.isCancelled else { return }
            _ = hosts.resolve(.success(loaded))
        } catch {
            SwiftyLogger.error("Failed to load history: \(error)")
            guard !Task.isCancelled else { return }
            if hosts.resolve(.failure(error)) { toast = .refreshFailed }
        }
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

/// How many requests a host has, and whether any of its exchanges failed.
private struct HostCounts: View {
    let summary: HostSummary

    var body: some View {
        if summary.failureCount > 0 {
            Image(systemName: "exclamationmark.triangle")
                .foregroundStyle(Color("StatusWarning"))
                .accessibilityLabel(Text("Recent Failures (\(summary.failureCount))"))
        }
        Text(summary.count, format: .number)
            .foregroundStyle(.secondary)
            .monospacedDigit()
    }
}

private struct DroppedExchangesBar: View {
    let count: Int
    let dismiss: () -> Void

    var body: some View {
        HStack {
            Text("\(count) exchanges could not be recorded")
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer(minLength: 8)
            Button("Dismiss", action: dismiss)
                .buttonStyle(.borderless)
                .accessibilityIdentifier("home.dismissDropped")
        }
        .font(.subheadline)
        .padding()
        .background(.bar)
    }
}

#Preview {
    HomeView()
        .environmentObject(Tuberose.default)
}
