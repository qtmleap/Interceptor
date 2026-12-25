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
    @EnvironmentObject private var client: Tuberose
    @Query(sort: \RecordGroup.host, order: .forward) private var groups: [RecordGroup]
    @State private var isPresented: Bool = false
    @State private var showCaptureSetup = false
    @State private var deletionError: String?

    var body: some View {
        List(content: {
            ForEach(groups, content: { group in
                NavigationLink(destination: {
                    RecordsView(group: group)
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
            FirstLaunchView(flow: .captureSetup, startCapture: { try await client.startVPNTunnel() })
                .tint(Color(uiColor: .systemBlue))
                .presentationDetents([.large])
                .modifier(CaptureSetupSheetSizing())
        }
        .alert("Unable to Delete", isPresented: Binding(get: { deletionError != nil }, set: { if !$0 { deletionError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: deletionError ?? "")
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
                .disabled(groups.isEmpty)
                .confirmationDialog(NSLocalizedString("LABEL_CLEAR_REQUESTS", comment: ""), isPresented: $isPresented, titleVisibility: .visible, actions: {
                    Button(role: .destructive, action: {
                        // 全削除
                        withAnimation(.spring) {
                            clearHistory()
                        }
                    }, label: {
                        Text("LABEL_CLEAR")
                    })
                }, message: {
                    Text("LABEL_CLEAR_REQUESTS_DESC")
                })
            })
        })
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
        do {
            try client.clearAllHistory(in: modelContext)
        } catch {
            SwiftyLogger.error("Failed to delete records: \(error)")
            deletionError = error.localizedDescription
        }
    }
}

#Preview {
    HomeView()
        .environmentObject(Tuberose.default)
}
