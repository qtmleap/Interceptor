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
import zlib

private struct DisclosureIndicator<Label: View>: View {
    @State private var isExpanded: Bool = true
    let label: () -> Label
    let items: [HTTP.Parameter]
    let isCookieList: Bool
    @Binding var toast: FeedbackToast?

    init(label: @escaping () -> Label, items: HTTP.Parameters, toast: Binding<FeedbackToast?>, isCookieList: Bool = false) {
        self.label = label
        self.items = items.values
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

/// The displayable form of a captured body.
struct BodyContent: Equatable {
    /// Binary bodies are cut off here so the preview stays responsive.
    static let hexDumpByteLimit = 64 * 1_024
    /// Cap JSON pretty-printing and syntax highlighting to avoid large-body allocations.
    static let jsonHighlightByteLimit = 512 * 1_024
    /// Cap decompressed gzip payloads to protect memory.
    static let maxDecompressedBytes = 4 * 1_024 * 1_024

    let text: String
    let isJSON: Bool

    init(data: Data) {
        let decoded = Self.decompressIfGzipped(data)
        if decoded.count <= Self.jsonHighlightByteLimit, let json = Self.prettyPrintedJSON(decoded) {
            text = json
            isJSON = true
            return
        }
        isJSON = false
        if let preview = Self.textPreview(decoded) {
            text = preview
        } else {
            text = Self.hexDump(decoded)
        }
    }

    /// `nil` when the payload is not UTF-8 text.
    private static func textPreview(_ data: Data) -> String? {
        var slice = data.prefix(jsonHighlightByteLimit)
        // NUL is valid UTF-8, but in practice it only appears in binary payloads.
        guard !slice.contains(0) else {
            return nil
        }
        var string = String(data: slice, encoding: .utf8)
        // The cut can split a character, which spans at most four bytes.
        if data.count > slice.count {
            for _ in 0 ..< 3 where string == nil {
                slice = slice.dropLast()
                string = String(data: slice, encoding: .utf8)
            }
        }
        guard let string, data.count > slice.count else {
            return string
        }
        return string + "\n… \(formattedByteCount(slice.count)) / \(formattedByteCount(data.count))"
    }

    private static func formattedByteCount(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    /// Inflates gzip payloads with a hard output cap.
    private static func decompressIfGzipped(_ data: Data) -> Data {
        guard data.count >= 2, data[data.startIndex] == 0x1F, data[data.index(after: data.startIndex)] == 0x8B else {
            return data
        }
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, 16 + MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { return data }
        defer { inflateEnd(&stream) }
        var output = Data()
        let chunkSize = 16_384
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        let ok: Bool = data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.bindMemory(to: Bytef.self).baseAddress else { return false }
            stream.next_in = UnsafeMutablePointer(mutating: baseAddress)
            stream.avail_in = uInt(data.count)
            while true {
                let produced: Int32 = buffer.withUnsafeMutableBytes { outBuf in
                    stream.next_out = outBuf.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    return inflate(&stream, Z_NO_FLUSH)
                }
                let written = chunkSize - Int(stream.avail_out)
                if written > 0 {
                    let remaining = maxDecompressedBytes - output.count
                    if remaining <= 0 { break }
                    output.append(buffer, count: min(written, remaining))
                    if output.count >= maxDecompressedBytes { break }
                }
                if produced == Z_STREAM_END { return true }
                if produced != Z_OK { return false }
            }
            return true
        }
        return ok && !output.isEmpty ? output : data
    }

    /// Accepts objects and arrays; bare fragments or expanded payloads over the highlight cap fall back to plain text.
    private static func prettyPrintedJSON(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(
                  withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes],
              ),
              pretty.count <= jsonHighlightByteLimit
        else {
            return nil
        }
        return String(data: pretty, encoding: .utf8)
    }

    /// Eight bytes per row keeps each line within a phone's width.
    private static func hexDump(_ data: Data) -> String {
        let bytes = [UInt8](data.prefix(hexDumpByteLimit))
        let digits = Array("0123456789abcdef")
        let rowLength = 8
        var lines = stride(from: 0, to: bytes.count, by: rowLength).map { offset in
            let row = bytes[offset ..< min(offset + rowLength, bytes.count)]
            // Four digits cover every offset below the byte limit.
            var line = String([12, 8, 4, 0].map { digits[(offset >> $0) & 0xF] }) + " "
            for byte in row {
                line.append(" ")
                line.append(digits[Int(byte >> 4)])
                line.append(digits[Int(byte & 0xF)])
            }
            line += String(repeating: "   ", count: rowLength - row.count) + "  "
            for byte in row {
                line.append((0x20 ... 0x7E).contains(byte) ? Character(UnicodeScalar(byte)) : ".")
            }
            return line
        }
        if data.count > bytes.count {
            lines.append("… \(formattedByteCount(bytes.count)) / \(formattedByteCount(data.count))")
        }
        return lines.joined(separator: "\n")
    }
}

/// Formats the body off the main actor, and only once it is actually opened.
private struct BodyView: View {
    let data: Data
    @State private var content: BodyContent?

    var body: some View {
        if let content {
            CodeInspectorView(text: content.text, language: content.isJSON ? .json : nil)
        } else {
            ProgressView()
                .task {
                    content = await Self.format(data)
                }
        }
    }

    private nonisolated static func format(_ data: Data) async -> BodyContent {
        BodyContent(data: data)
    }
}

/// Takes the raw bytes so that nothing is decompressed or parsed until the link is followed.
private struct BodyLink: View {
    let title: LocalizedStringKey
    let data: Data

    var body: some View {
        NavigationLink(destination: {
            BodyView(data: data)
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

    var RequestView: some View {
        List(content: {
            SummaryRow(title: record.method, path: record.path)
                .listRowSeparator(.hidden)
            DisclosureIndicator(label: {
                SectionTitle("LABEL_RECORD_HEADER")
            }, items: record.request.headers, toast: $toast)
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
            if let data = record.request.data, !data.isEmpty {
                BodyLink(title: "LABEL_REQUEST_BODY", data: data)
            }
        })
        .tag(0)
    }

    var ResponseView: some View {
        List(content: {
            SummaryRow(title: "\(record.code) \(record.phrase)", path: record.path)
                .listRowSeparator(.hidden)
            DisclosureIndicator(label: {
                SectionTitle("LABEL_RECORD_HEADER")
            }, items: record.response.headers, toast: $toast)
                .listRowSeparator(.hidden)
            if !record.response.cookies.isEmpty {
                DisclosureIndicator(label: {
                    SectionTitle("LABEL_RECORD_SET_COOKIE")
                }, items: record.response.cookies, toast: $toast, isCookieList: true)
                    .listRowSeparator(.hidden)
            }
            if let data = record.response.data, !data.isEmpty {
                BodyLink(title: "LABEL_RESPONSE_BODY", data: data)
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
