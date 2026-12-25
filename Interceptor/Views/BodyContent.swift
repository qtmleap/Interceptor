import Foundation

/// The displayable form of a captured body.
struct BodyContent: Equatable {
    /// Binary bodies are cut off here so the preview stays responsive.
    static let hexDumpByteLimit = 64 * 1_024
    /// Cap JSON pretty-printing and syntax highlighting to avoid large-body allocations.
    static let jsonHighlightByteLimit = 512 * 1_024
    /// Cap decompressed payloads to protect memory.
    static let maxDecompressedBytes = 4 * 1_024 * 1_024

    let text: String
    let isJSON: Bool
    /// Set when `text` is a label explaining why there is nothing to preview.
    let isUnavailable: Bool
    /// Set when the decoded body was cut off at `maxDecompressedBytes`.
    let isPreviewLimited: Bool

    init(data: Data, contentEncoding: String? = nil) {
        let decoded: Data
        switch BodyDecoder.decode(data, contentEncoding: contentEncoding, limit: Self.maxDecompressedBytes) {
            case let .decoded(output, isCapped):
                decoded = output
                isPreviewLimited = isCapped
                isUnavailable = false
            case let .unsupported(encoding):
                text = String.localizedStringWithFormat(String(localized: "BODY_UNSUPPORTED_ENCODING"), encoding)
                (isJSON, isUnavailable, isPreviewLimited) = (false, true, false)
                return
            case let .failed(encoding):
                text = String.localizedStringWithFormat(String(localized: "BODY_DECODE_FAILED"), encoding)
                (isJSON, isUnavailable, isPreviewLimited) = (false, true, false)
                return
        }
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
