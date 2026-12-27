import Foundation

/// Grammar-only JSON check for presentation. Unlike the strict parser it accepts duplicate keys and numbers of any
/// size, because the text is only re-indented and never re-encoded.
enum JSONSyntax {
    /// Deeper documents would make the indentation alone enormous.
    static let maxDepth = 128

    /// Whether `bytes` is exactly one well-formed object or array.
    static func isContainer(_ bytes: [UInt8]) -> Bool {
        var scanner = Scanner(bytes: bytes)
        scanner.skipSpace()
        guard let first = scanner.peek, first == UInt8(ascii: "{") || first == UInt8(ascii: "["),
              scanner.value(depth: 0) else { return false }
        scanner.skipSpace()
        return scanner.peek == nil
    }

    private struct Scanner {
        let bytes: [UInt8]
        var index = 0

        var peek: UInt8? {
            index < bytes.count ? bytes[index] : nil
        }

        mutating func skipSpace() {
            while let byte = peek, byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
                index += 1
            }
        }

        mutating func take(_ character: Unicode.Scalar) -> Bool {
            guard peek == UInt8(ascii: character) else { return false }
            index += 1
            return true
        }

        mutating func value(depth: Int) -> Bool {
            switch peek {
                case UInt8(ascii: "{"): container(closing: "}", depth: depth + 1)
                case UInt8(ascii: "["): container(closing: "]", depth: depth + 1)
                case UInt8(ascii: "\""): string()
                case UInt8(ascii: "t"): literal("true")
                case UInt8(ascii: "f"): literal("false")
                case UInt8(ascii: "n"): literal("null")
                default: number()
            }
        }

        private mutating func container(closing: Unicode.Scalar, depth: Int) -> Bool {
            guard depth <= JSONSyntax.maxDepth else { return false }
            index += 1
            skipSpace()
            if take(closing) { return true }
            while true {
                if closing == "}" {
                    guard peek == UInt8(ascii: "\""), string() else { return false }
                    skipSpace()
                    guard take(":") else { return false }
                    skipSpace()
                }
                guard value(depth: depth) else { return false }
                skipSpace()
                if take(closing) { return true }
                guard take(",") else { return false }
                skipSpace()
            }
        }

        private mutating func literal(_ word: String) -> Bool {
            let end = index + word.utf8.count
            guard end <= bytes.count, bytes[index ..< end].elementsEqual(word.utf8) else { return false }
            index = end
            return true
        }

        private mutating func string() -> Bool {
            index += 1
            while let byte = peek {
                index += 1
                switch byte {
                    case UInt8(ascii: "\""): return true
                    case 0 ..< 0x20: return false
                    case UInt8(ascii: "\\"):
                        guard escape() else { return false }
                    default: continue
                }
            }
            return false
        }

        private mutating func escape() -> Bool {
            guard let byte = peek else { return false }
            index += 1
            guard byte == UInt8(ascii: "u") else { return "\"\\/bfnrt".utf8.contains(byte) }
            let end = index + 4
            guard end <= bytes.count, bytes[index ..< end].allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }) else { return false }
            index = end
            return true
        }

        private mutating func digits() -> Bool {
            let start = index
            while let byte = peek, (0x30 ... 0x39).contains(byte) {
                index += 1
            }
            return index > start
        }

        private mutating func number() -> Bool {
            _ = take("-")
            // A leading zero stands alone.
            guard take("0") || digits() else { return false }
            if take("."), !digits() { return false }
            if take("e") || take("E") {
                _ = take("+") || take("-")
                return digits()
            }
            return true
        }
    }
}
