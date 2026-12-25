//
//  RecordView.swift
//  Interceptor
//
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import Mudmouth
import SwiftData
import SwiftUI
@_spi(Advanced) import SwiftUIIntrospect
import SwiftyLogger
import TreeSitterJSONRunestone

private struct DisclosureIndicator<Label: View>: View {
    @State private var isExpanded: Bool = true
    let label: () -> Label
    let items: [DisplayParameter]
    let isCookieList: Bool
    @Binding var toast: FeedbackToast?

    init(label: @escaping () -> Label, items: [DisplayParameter], toast: Binding<FeedbackToast?>, isCookieList: Bool = false) {
        self.label = label
        self.items = items
        self.isCookieList = isCookieList
        _toast = toast
    }

    var body: some View {
        DisclosureGroup(isExpanded: $isExpanded, content: {
            // Identify rows by position: headers such as `Set-Cookie` can repeat verbatim.
            ForEach(Array(items.enumerated()), id: \.offset, content: { _, item in
                ParameterRow(key: item.key, value: item.value, alwaysSensitive: isCookieList) {
                    toast = FeedbackToast("Copied")
                }
            })
            .listRowSeparator(.visible)
        }, label: {
            label()
        })
    }
}

/// Read-only context: the full path wraps and stays selectable instead of being truncated.
private struct SummaryRow: View {
    let title: String
    let path: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4, content: {
            Text(title)
                .font(.headline)
            Text(path)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        })
        .textSelection(.enabled)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct SectionTitle: View {
    let key: LocalizedStringKey

    init(_ key: LocalizedStringKey) {
        self.key = key
    }

    var body: some View {
        Text(key)
            .font(.headline)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Formats the body off the main actor, and only once it is actually opened.
private struct BodyView: View {
    let captured: CapturedBody
    @State private var content: BodyContent?

    var body: some View {
        if let content {
            preview(content)
                .safeAreaInset(edge: .top, spacing: 0) {
                    VStack(spacing: 4) {
                        if captured.isTruncated {
                            notice("BODY_TRUNCATED")
                        }
                        if content.isPreviewLimited {
                            notice("BODY_PREVIEW_LIMITED")
                        }
                        if content.isIncomplete {
                            notice("BODY_INCOMPLETE", systemImage: "exclamationmark.triangle.fill")
                        }
                    }
                }
        } else {
            ProgressView()
                .task {
                    content = await Self.format(captured)
                }
        }
    }

    @ViewBuilder
    private func preview(_ content: BodyContent) -> some View {
        if content.isUnavailable {
            ContentUnavailableView(content.text, systemImage: "eye.slash")
        } else {
            CodeInspectorView(text: content.text, language: content.isJSON ? .json : nil)
        }
    }

    private func notice(_ key: LocalizedStringKey, systemImage: String = "scissors") -> some View {
        Label(key, systemImage: systemImage)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
            .background(.bar)
    }

    private nonisolated static func format(_ captured: CapturedBody) async -> BodyContent {
        BodyContent(data: captured.data, contentEncoding: captured.contentEncoding)
    }
}

/// Takes the raw bytes so that nothing is decompressed or parsed until the link is followed.
private struct BodyLink: View {
    let title: LocalizedStringKey
    let captured: CapturedBody

    var body: some View {
        NavigationLink(destination: {
            BodyView(captured: captured)
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
        }, label: {
            SectionTitle("LABEL_RECORD_BODY")
        })
        .listRowSeparator(.hidden)
    }
}

struct RecordView: View {
    private enum Phase {
        case loading
        case loaded(RecordDetail)
        /// The record was pruned or deleted.
        case unavailable
        /// It could not be read, so it may well still exist.
        case failed(any Error)
    }

    let recordID: UUID
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase
    @EnvironmentObject private var client: Tuberose
    @State private var phase = Phase.loading
    @State private var selection: Int = 0
    @State private var toast: FeedbackToast?
    @State private var attempt = 0

    init(recordID: UUID) {
        self.recordID = recordID
    }

    /// What restarts the load from the beginning. A change of the history only queues another one.
    private struct ReloadTrigger: Equatable {
        let isActive: Bool
        let attempt: Int
    }

    private func requestView(_ record: RecordDetail) -> some View {
        List(content: {
            SummaryRow(title: record.method, path: SensitivePathRedactor.redact(record.path))
                .listRowSeparator(.hidden)
            DisclosureIndicator(label: {
                SectionTitle("LABEL_RECORD_HEADER")
            }, items: record.requestHeaders, toast: $toast)
                .listRowSeparator(.hidden)
            if !record.queries.isEmpty {
                DisclosureIndicator(label: {
                    SectionTitle("LABEL_RECORD_QUERY")
                }, items: record.queries, toast: $toast)
                    .listRowSeparator(.hidden)
            }
            if !record.cookies.isEmpty {
                DisclosureIndicator(label: {
                    SectionTitle("LABEL_RECORD_COOKIE")
                }, items: record.cookies, toast: $toast, isCookieList: true)
                    .listRowSeparator(.hidden)
            }
            if let body = record.requestBody {
                BodyLink(title: "LABEL_REQUEST_BODY", captured: body)
            }
        })
        .tag(0)
    }

    private func responseView(_ record: RecordDetail) -> some View {
        List(content: {
            SummaryRow(title: "\(record.code) \(record.phrase)", path: SensitivePathRedactor.redact(record.path))
                .listRowSeparator(.hidden)
            DisclosureIndicator(label: {
                SectionTitle("LABEL_RECORD_HEADER")
            }, items: record.responseHeaders, toast: $toast)
                .listRowSeparator(.hidden)
            if !record.responseCookies.isEmpty {
                DisclosureIndicator(label: {
                    SectionTitle("LABEL_RECORD_SET_COOKIE")
                }, items: record.responseCookies, toast: $toast, isCookieList: true)
                    .listRowSeparator(.hidden)
            }
            if let body = record.responseBody {
                BodyLink(title: "LABEL_RESPONSE_BODY", captured: body)
            }
        })
        .tag(1)
    }

    var SegmentControl: some View {
        Picker(selection: $selection, content: {
            Text("LABEL_RECORD_REQUEST")
                .tag(0)
            Text("LABEL_RECORD_RESPONSE")
                .tag(1)
        }, label: {
            Text("LABEL_RECORD_REQUEST")
        })
        .pickerStyle(.segmented)
        // 有効化すると最初の表示が表示されないかつNavigationLinkで遷移できなくなる
        //        .introspect(.picker(style: .segmented), on: .iOS(.v17...), customize: { controller in
        //            controller.selectedSegmentTintColor = .systemBlue
        //        })
    }

    var body: some View {
        content
            .feedbackToast($toast)
            .listStyle(.plain)
            .navigationBarTitleDisplayMode(.inline)
            // Runs on appear, and again after a return to the app, a change of the history or a retry.
            .coalescedReload(revision: client.historyRevision,
                             restart: ReloadTrigger(isActive: scenePhase == .active, attempt: attempt))
            {
                await reload()
            }
    }

    @ViewBuilder
    private var content: some View {
        switch phase {
            case .loading:
                ProgressView()
            case let .loaded(record):
                TabView(selection: $selection, content: {
                    requestView(record)
                    responseView(record)
                })
                .toolbar(content: {
                    ToolbarItem(placement: .navigation, content: {
                        SegmentControl
                    })
                })
                .tabViewStyle(.page(indexDisplayMode: .never))
            case .unavailable:
                ContentUnavailableView("Record No Longer Available", systemImage: "trash")
            case let .failed(error):
                LoadFailureView(title: "Unable to Load Record", error: error) {
                    phase = .loading
                    attempt += 1
                }
        }
    }

    private func reload() async {
        // The trigger also fires on the way out of the foreground.
        guard scenePhase == .active else { return }
        let (id, container) = (recordID, modelContext.container)
        do {
            // The copy on screen never changes, so afterwards only ask whether the record is still there.
            if case .loaded = phase {
                let exists = try await detachedCancellable {
                    try RecordDetail.exists(id: id, in: container)
                }
                guard !Task.isCancelled else { return }
                if !exists { phase = .unavailable }
                return
            }
            let detail = try await detachedCancellable {
                try RecordDetail.load(id: id, in: container)
            }
            guard !Task.isCancelled else { return }
            phase = detail.map(Phase.loaded) ?? .unavailable
        } catch is CancellationError {
            // A newer reload replaced this one, or the app left the foreground.
        } catch {
            SwiftyLogger.error("Failed to load record: \(error)")
            guard !Task.isCancelled else { return }
            switch phase {
                // A copy already on screen stays; a failed read does not mean the record is gone.
                case .loaded: toast = .refreshFailed
                case .unavailable: break
                case .loading, .failed: phase = .failed(error)
            }
        }
    }
}

#Preview {
    NavigationView(content: {
        RecordView(recordID: UUID())
    })
    .environmentObject(Tuberose.default)
    .introspect(.navigationSplitView, on: .iOS(.v17...), customize: { controller in
        controller.preferredDisplayMode = .oneBesideSecondary
        controller.preferredSplitBehavior = .displace
        controller.presentsWithGesture = false
    })
}
