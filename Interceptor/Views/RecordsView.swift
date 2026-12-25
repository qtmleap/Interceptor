//
//  RecordsView.swift
//  Interceptor
//
//  Created by devonly on 2025/08/16.
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import Mudmouth
import NIOHTTP1
import SwiftUI
@_spi(Advanced) import SwiftUIIntrospect

private struct RecordRow: View {
    let record: Record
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
                Text(record.capturedAt.formatted(date: .omitted, time: .standard))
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
    let group: RecordGroup
    @State private var searchText = ""

    /// SwiftData does not guarantee relationship ordering, so sort explicitly (newest first).
    static func sortedRecords(_ records: [Record]) -> [Record] {
        records.sorted { lhs, rhs in
            if lhs.capturedAt != rhs.capturedAt {
                return lhs.capturedAt > rhs.capturedAt
            }
            return lhs.id.uuidString > rhs.id.uuidString
        }
    }

    /// Matches the path, method or status code, ignoring case. A blank query keeps everything.
    static func filteredRecords(_ records: [Record], query: String) -> [Record] {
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
        let records = Self.filteredRecords(Self.sortedRecords(group.records), query: searchText)
        List(content: {
            ForEach(records, content: { record in
                NavigationLink(destination: {
                    RecordView(record: record)
                }, label: {
                    RecordRow(record: record)
                })
            })
        })
        .listStyle(.plain)
        .overlay {
            if records.isEmpty, !searchText.isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        }
        .searchable(text: $searchText)
        .navigationTitle(group.host)
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension Record {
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
        RecordsView(group: .init())
    })
    .introspect(.navigationSplitView, on: .iOS(.v17...), customize: { controller in
        controller.preferredDisplayMode = .oneBesideSecondary
        controller.preferredSplitBehavior = .displace
        controller.presentsWithGesture = false
    })
}
