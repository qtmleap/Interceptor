import AutomationCore
import Foundation

/// Presentation-only JSON layout. Validates with the strict parser, then rewrites only the whitespace outside
/// strings, so number lexemes, key order and string escapes survive byte for byte. Anything that is not valid,
/// or that would exceed `maxBytes` once indented, comes back unchanged.
enum JSONPrettyPrinter {
    static func format(_ text: String, maxBytes: Int, objectOnly: Bool = true) -> String {
        let raw = Array(text.utf8)
        guard raw.count <= maxBytes, let value = try? JSONValue(parsing: Data(raw)),
              !objectOnly || value.objectValue != nil
        else { return text }
        let (output, isComplete) = layout(raw, maxBytes: maxBytes)
        return isComplete ? String(decoding: output, as: UTF8.self) : text
    }

    /// Indents any well-formed object or array, keeping duplicate keys, key order and number spellings as written.
    /// `nil` for anything else, or when the result would exceed `maxBytes`.
    static func formatLossless(_ data: Data, maxBytes: Int) -> String? {
        var raw = Array(data)
        if raw.starts(with: [0xEF, 0xBB, 0xBF]) { raw.removeFirst(3) }
        guard raw.count <= maxBytes, String(bytes: raw, encoding: .utf8) != nil, JSONSyntax.isContainer(raw) else { return nil }
        let (output, isComplete) = layout(raw, maxBytes: maxBytes)
        return isComplete ? String(decoding: output, as: UTF8.self) : nil
    }

    /// Indents `raw`, known to be well-formed JSON. Deep nesting expands a compact payload a hundredfold, so this stops
    /// before the output would pass `maxBytes` instead of measuring it afterwards. `output` is partial in that case.
    static func layout(_ raw: [UInt8], maxBytes: Int) -> (output: [UInt8], isComplete: Bool) {
        var out = [UInt8](), depth = 0, index = 0
        out.reserveCapacity(min(raw.count * 2, max(maxBytes, 0)))
        /// Grows straight to the budget, since doubling could reserve well past it.
        func reserve(_ count: Int) {
            if out.count + count > out.capacity { out.reserveCapacity(maxBytes) }
        }
        func emit(_ bytes: some Collection<UInt8>) -> Bool {
            guard bytes.count <= maxBytes - out.count else { return false }
            reserve(bytes.count)
            out.append(contentsOf: bytes)
            return true
        }
        func newline() -> Bool {
            guard depth * 2 < maxBytes - out.count else { return false }
            reserve(depth * 2 + 1)
            out.append(0x0A)
            out.append(contentsOf: repeatElement(0x20, count: depth * 2))
            return true
        }
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }
        while index < raw.count {
            let byte = raw[index]
            var fits = true
            switch byte {
                case 0x22:
                    var end = index + 1
                    while raw[end] != 0x22 {
                        end += raw[end] == 0x5C ? 2 : 1
                    }
                    fits = emit(raw[index ... end]); index = end + 1
                case UInt8(ascii: "{"), UInt8(ascii: "["):
                    var next = index + 1
                    while isSpace(raw[next]) { next += 1 }
                    if raw[next] == (byte == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")) {
                        fits = emit([byte, raw[next]]); index = next + 1
                    } else {
                        depth += 1; fits = emit([byte]) && newline(); index += 1
                    }
                case UInt8(ascii: "}"), UInt8(ascii: "]"):
                    depth -= 1; fits = newline() && emit([byte]); index += 1
                case UInt8(ascii: ","):
                    fits = emit([byte]) && newline(); index += 1
                case UInt8(ascii: ":"):
                    fits = emit([byte, 0x20]); index += 1
                case _ where isSpace(byte):
                    index += 1
                default:
                    fits = emit(CollectionOfOne(byte)); index += 1
            }
            guard fits else { return (out, false) }
        }
        return (out, true)
    }
}
