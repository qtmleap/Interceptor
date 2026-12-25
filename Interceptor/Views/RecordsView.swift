//
//  RecordsView.swift
//  Interceptor
//
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import Mudmouth
import NIOHTTP1
import SwiftData
import SwiftUI
@_spi(Advanced) import SwiftUIIntrospect
import SwiftyLogger

private struct RecordRow: View {
    let record: RecordSummary
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 4))
        VStack(alignment: .leading, spacing: 2, content: {
            layout {
                Circle()
                    .fill(record.foregroundColor)
                    .frame(width: 12, height: 12)
                    .overlay { Circle().strokeBorder(.primary, lineWidth: 1) }
                    .accessibilityHidden(true)
                Text(record.method)
                    .font(.subheadline)
                    .fontWeight(.bold)
                    .foregroundStyle(.primary)
                Text(record.code, format: .number)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Text(record.phrase)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                // A spacer in the vertical layout would add height instead of pushing the time aside.
                if !dynamicTypeSize.isAccessibilitySize {
                    Spacer(minLength: 8)
                }
                Text(record.timestamp.formatted(date: .omitted, time: .standard))
                    .font(.subheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 1)
                    .layoutPriority(1)
            }
            Text(SensitivePathRedactor.redact(record.path))
                .font(.body)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                .truncationMode(.middle)
        })
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

struct RecordsView: View {
    /// The host, not the group: the group may be deleted while this screen is open.
    let host: String
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var client: Tuberose
    @State private var phase = LoadPhase<[RecordSummary]>.loading
    @State private var recentFailures = RecentFailuresState()
    @State private var attempt = 0
    @State private var searchText = ""
    @State private var toast: FeedbackToast?

    /// What restarts the load from the beginning. A change of the history only queues another one.
    private struct ReloadTrigger: Equatable {
        let isActive: Bool
        let attempt: Int
    }

    /// Newest first, with the ID as a tie-breaker so the order is stable.
    nonisolated static func sortedRecords(_ records: [RecordSummary]) -> [RecordSummary] {
        records.sorted { lhs, rhs in
            if lhs.timestamp != rhs.timestamp {
                return lhs.timestamp > rhs.timestamp
            }
            return lhs.id.uuidString > rhs.id.uuidString
        }
    }

    /// Matches the path, method or status code, ignoring case. A blank query keeps everything.
    nonisolated static func filteredRecords(_ records: [RecordSummary], query: String) -> [RecordSummary] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            return records
        }
        return records.filter { record in
            record.path.localizedCaseInsensitiveContains(query)
                || record.method.localizedCaseInsensitiveContains(query)
                || String(record.code).localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        // A blank query is no search, here as in the filter.
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let records = Self.filteredRecords(phase.value ?? [], query: query)
        // A search is over the recorded requests, so failures step aside.
        let failureCount = query.isEmpty ? recentFailures.failures.count : 0
        // With nothing else to show, the overlay says it instead.
        let showsFailureError = query.isEmpty && recentFailures.error != nil && !(records.isEmpty && failureCount == 0)
        List(content: {
            if showsFailureError {
                RecentFailuresErrorRow { attempt += 1 }
            }
            if failureCount > 0 {
                NavigationLink {
                    RecentFailuresView(host: host)
                } label: {
                    Label("Recent Failures (\(failureCount))", systemImage: "exclamationmark.triangle")
                }
                .accessibilityIdentifier("records.recentFailures")
            }
            ForEach(records, content: { record in
                NavigationLink(destination: {
                    RecordView(recordID: record.id)
                }, label: {
                    RecordRow(record: record)
                })
            })
        })
        .listStyle(.plain)
        // The empty state would cover the link to the failures, which are something to show.
        .overlay { status(isEmpty: records.isEmpty && failureCount == 0, query: query) }
        // Runs on appear, and again after a return to the app, a change of the history or a retry.
        .coalescedReload(revision: client.historyRevision,
                         restart: ReloadTrigger(isActive: scenePhase == .active, attempt: attempt))
        {
            await reload()
        }
        .refreshable { await reload() }
        .feedbackToast($toast)
        .searchable(text: $searchText)
        .navigationTitle(host)
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func status(isEmpty: Bool, query: String) -> some View {
        switch phase {
            case .loading:
                ProgressView()
            case .loaded:
                if isEmpty, !query.isEmpty {
                    ContentUnavailableView.search(text: query)
                } else if isEmpty, let error = recentFailures.error {
                    LoadFailureView(title: "Unable to Load Recent Failures", error: error) { attempt += 1 }
                } else if isEmpty {
                    ContentUnavailableView("EMPTY_REQUESTS_TITLE", systemImage: "tray")
                }
            case let .failed(error):
                LoadFailureView(title: "Unable to Load Requests", error: error) {
                    phase = .loading
                    attempt += 1
                }
        }
    }

    private func reload() async {
        // The trigger also fires on the way out of the foreground.
        guard scenePhase == .active else { return }
        let (host, container, source) = (host, modelContext.container, client.captureFailures)
        let readFailures = await RecentFailuresState.read(source)
        guard !Task.isCancelled else { return }
        recentFailures.resolve(readFailures.map { RecentFailuresSection.failures($0, host: host) })
        let worker = Task.detached(priority: .userInitiated) {
            try Self.sortedRecords(RecordSummary.load(host: host, in: container))
        }
        do {
            let loaded = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled else { return }
            _ = phase.resolve(.success(loaded))
        } catch is CancellationError {
            // A newer reload replaced this one.
        } catch {
            SwiftyLogger.error("Failed to load history: \(error)")
            guard !Task.isCancelled else { return }
            if phase.resolve(.failure(error)) { toast = .refreshFailed }
        }
    }
}

extension RecordSummary {
    var foregroundColor: Color {
        switch method {
            case HTTPMethod.GET.rawValue:
                .blue
            case HTTPMethod.POST.rawValue:
                .green
            case HTTPMethod.PATCH.rawValue:
                .orange
            case HTTPMethod.PUT.rawValue:
                .pink
            case HTTPMethod.DELETE.rawValue:
                .red
            default:
                .primary
        }
    }
}

#Preview {
    NavigationView(content: {
        RecordsView(host: "localhost")
    })
    .environmentObject(Tuberose.default)
    .introspect(.navigationSplitView, on: .iOS(.v17...), customize: { controller in
        controller.preferredDisplayMode = .oneBesideSecondary
        controller.preferredSplitBehavior = .displace
        controller.presentsWithGesture = false
    })
}
