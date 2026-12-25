//
//  RecordView.swift
//  Interceptor
//
//  Created by devonly on 2025/08/16.
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import Mudmouth
import SwiftUI
@_spi(Advanced) import SwiftUIIntrospect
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

/// One name and value shown in a parameter list.
private struct DisplayParameter {
    let key: String
    let value: String
}

/// A captured body as recorded, before any decoding.
private struct CapturedBody {
    let data: Data
    let contentEncoding: String
    let isTruncated: Bool

    init(data: Data, headers: [HeaderField], isTruncated: Bool) {
        self.data = data
        contentEncoding = headers.filter { $0.name.caseInsensitiveCompare("Content-Encoding") == .orderedSame }
            .map(\.value)
            .joined(separator: ",")
        self.isTruncated = isTruncated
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

    private func notice(_ key: LocalizedStringKey) -> some View {
        Label(key, systemImage: "scissors")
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
    let record: Record
    @State private var isExpanded: Bool = true
    @State private var selection: Int = 0
    @State private var toast: FeedbackToast?

    /// Keeps the wire order and every repeated name.
    private func parameters(_ fields: [HeaderField]) -> [DisplayParameter] {
        fields.map { DisplayParameter(key: $0.name, value: $0.value) }
    }

    private func parameters(_ parameters: HTTP.Parameters) -> [DisplayParameter] {
        parameters.values.map { DisplayParameter(key: $0.key, value: $0.value) }
    }

    var RequestView: some View {
        List(content: {
            SummaryRow(title: record.method, path: SensitivePathRedactor.redact(record.path))
                .listRowSeparator(.hidden)
            DisclosureIndicator(label: {
                SectionTitle("LABEL_RECORD_HEADER")
            }, items: parameters(record.request.orderedHeaders), toast: $toast)
                .listRowSeparator(.hidden)
            if !record.queries.isEmpty {
                DisclosureIndicator(label: {
                    SectionTitle("LABEL_RECORD_QUERY")
                }, items: parameters(record.queries), toast: $toast)
                    .listRowSeparator(.hidden)
            }
            if !record.cookies.isEmpty {
                DisclosureIndicator(label: {
                    SectionTitle("LABEL_RECORD_COOKIE")
                }, items: parameters(record.cookies), toast: $toast, isCookieList: true)
                    .listRowSeparator(.hidden)
            }
            if let data = record.request.data, !data.isEmpty {
                BodyLink(title: "LABEL_REQUEST_BODY", captured: CapturedBody(
                    data: data, headers: record.request.orderedHeaders, isTruncated: record.request.isBodyTruncated,
                ))
            }
        })
        .tag(0)
    }

    var ResponseView: some View {
        List(content: {
            SummaryRow(title: "\(record.code) \(record.phrase)", path: SensitivePathRedactor.redact(record.path))
                .listRowSeparator(.hidden)
            DisclosureIndicator(label: {
                SectionTitle("LABEL_RECORD_HEADER")
            }, items: parameters(record.response.orderedHeaders), toast: $toast)
                .listRowSeparator(.hidden)
            if !record.response.cookies.isEmpty {
                DisclosureIndicator(label: {
                    SectionTitle("LABEL_RECORD_SET_COOKIE")
                }, items: parameters(record.response.cookies), toast: $toast, isCookieList: true)
                    .listRowSeparator(.hidden)
            }
            if let data = record.response.data, !data.isEmpty {
                BodyLink(title: "LABEL_RESPONSE_BODY", captured: CapturedBody(
                    data: data, headers: record.response.orderedHeaders, isTruncated: record.response.isBodyTruncated,
                ))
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
        TabView(selection: $selection, content: {
            RequestView
            ResponseView
        })
        .toolbar(content: {
            ToolbarItem(placement: .navigation, content: {
                SegmentControl
            })
        })
        .tabViewStyle(.page(indexDisplayMode: .never))
        .feedbackToast($toast)
        .listStyle(.plain)
        //        .navigationTitle(record.path)
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview {
    NavigationView(content: {
        RecordsView(group: .init())
    })
    .introspect(.navigationSplitView, on: .iOS(.v17...), customize: { controller in
        controller.preferredDisplayMode = .oneBesideSecondary
        controller.preferredSplitBehavior = .displace
        controller.presentsWithGesture = false
    })
}
