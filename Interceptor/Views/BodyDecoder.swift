import Compression
import Foundation
import zlib

/// Undoes `Content-Encoding` for display with a hard output cap.
enum BodyDecoder {
    /// Ordered from best to worst.
    enum Status: Int, Comparable {
        case complete
        /// Output cut off at the limit.
        case capped
        /// The decoder failed or ran out of input, so the output is only a part of the body.
        case incompleteOrCorrupt

        static func < (lhs: Self, rhs: Self) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    enum Output: Equatable {
        case decoded(Data, status: Status)
        case unsupported(String)
        case failed(String)
    }

    private typealias Layer = (data: Data, status: Status)

    private static let supported: Set<String> = ["gzip", "x-gzip", "deflate", "br"]

    static func decode(_ data: Data, contentEncoding: String?, limit: Int) -> Output {
        var encodings = (contentEncoding ?? "").lowercased().split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && $0 != "identity" }
        // Records without the header are still recognized by the gzip magic number.
        if encodings.isEmpty, isGzip(data) {
            encodings = ["gzip"]
        }
        if let unknown = encodings.first(where: { !supported.contains($0) }) {
            return .unsupported(unknown)
        }
        var current = data
        var status = Status.complete
        // Encodings are listed in the order they were applied.
        for encoding in encodings.reversed() where !current.isEmpty {
            let result: Layer?
            switch encoding {
                case "br":
                    result = brotli(current, limit: limit)
                case "deflate":
                    result = deflate(current, limit: limit)
                default:
                    // A gzip header over plain bytes means the body was already decoded.
                    guard isGzip(current) else { continue }
                    result = gunzip(current, limit: limit)
            }
            // Compressed bytes are not readable text, so text that fails to decode was recorded already decoded.
            // The decoder may still have produced a few meaningless bytes from it.
            if result?.status ?? .incompleteOrCorrupt == .incompleteOrCorrupt, isPlainText(current) { continue }
            guard let result else { return .failed(encoding) }
            current = result.data
            // A layer cut off at the cap leaves the next one short, which is not corruption.
            if status != .capped || result.status != .incompleteOrCorrupt {
                status = max(status, result.status)
            }
        }
        if current.count > limit {
            return .decoded(Data(current.prefix(limit)), status: max(status, .capped))
        }
        return .decoded(current, status: status)
    }

    private static func isGzip(_ data: Data) -> Bool {
        data.starts(with: [0x1F, 0x8B])
    }

    private static func hasZlibHeader(_ data: Data) -> Bool {
        let head = [UInt8](data.prefix(2))
        return head.count == 2 && head[0] & 0x0F == 8 && (Int(head[0]) << 8 | Int(head[1])) % 31 == 0
    }

    private static func isPlainText(_ data: Data) -> Bool {
        !data.contains(0) && String(data: data, encoding: .utf8) != nil
    }

    /// A gzip body may be several members back to back; all of them belong to it.
    private static func gunzip(_ data: Data, limit: Int) -> Layer? {
        var rest = data[...]
        var output = Data()
        while true {
            let member = inflateZlib(Data(rest), windowBits: MAX_WBITS + 16, limit: limit - output.count)
            output.append(member.output)
            switch member.end {
                case .capped: return (output, .capped)
                case .failed: return output.isEmpty ? nil : (output, .incompleteOrCorrupt)
                case let .finished(consumed): rest = rest.dropFirst(consumed)
            }
            // Zero padding after the last member is harmless; anything else is not.
            if rest.allSatisfy({ $0 == 0 }) { return (output, .complete) }
            if !isGzip(Data(rest.prefix(2))) { return (output, .incompleteOrCorrupt) }
        }
    }

    /// HTTP `deflate` is usually zlib wrapped, but some servers send the raw stream.
    private static func deflate(_ data: Data, limit: Int) -> Layer? {
        let windows = hasZlibHeader(data) ? [MAX_WBITS, -MAX_WBITS] : [-MAX_WBITS]
        for windowBits in windows {
            let result = inflateZlib(data, windowBits: windowBits, limit: limit)
            switch result.end {
                case .capped: return (result.output, .capped)
                case let .finished(consumed): return (result.output, consumed == data.count ? .complete : .incompleteOrCorrupt)
                case .failed:
                    if !result.output.isEmpty { return (result.output, .incompleteOrCorrupt) }
            }
        }
        return nil
    }

    private enum End {
        /// The stream ended properly, including its checksum, after `consumed` input bytes.
        case finished(consumed: Int)
        case capped
        case failed
    }

    /// Uses zlib rather than the Compression framework, which neither verifies the checksum nor reports where a
    /// stream ended.
    private static func inflateZlib(_ input: Data, windowBits: Int32, limit: Int) -> (output: Data, end: End) {
        // zlib keeps a pointer back to the stream, so it must not move.
        let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
        stream.initialize(to: z_stream())
        defer { stream.deallocate() }
        guard inflateInit2_(stream, windowBits, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            return (Data(), .failed)
        }
        defer { inflateEnd(stream) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        var output = Data()
        let end = input.withUnsafeBytes { raw -> End in
            guard let source = raw.bindMemory(to: Bytef.self).baseAddress else { return .failed }
            stream.pointee.next_in = UnsafeMutablePointer(mutating: source)
            stream.pointee.avail_in = uInt(raw.count)
            while true {
                let (code, written) = buffer.withUnsafeMutableBufferPointer { destination -> (Int32, Int) in
                    stream.pointee.next_out = destination.baseAddress
                    stream.pointee.avail_out = uInt(destination.count)
                    let code = inflate(stream, Z_NO_FLUSH)
                    return (code, destination.count - Int(stream.pointee.avail_out))
                }
                output.append(contentsOf: buffer[0 ..< written])
                if output.count > limit {
                    output = Data(output.prefix(limit))
                    return .capped
                }
                if code == Z_STREAM_END {
                    return .finished(consumed: raw.count - Int(stream.pointee.avail_in))
                }
                // Truncated input ends in `Z_BUF_ERROR` once no more progress is possible.
                if code != Z_OK { return .failed }
            }
        }
        return (output, end)
    }

    /// `nil` when nothing could be decoded.
    private static func brotli(_ input: Data, limit: Int) -> Layer? {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_BROTLI) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(stream) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        var output = Data()
        return input.withUnsafeBytes { raw -> Layer? in
            guard let source = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            stream.pointee.src_ptr = source
            stream.pointee.src_size = raw.count
            while true {
                let remaining = stream.pointee.src_size
                let (status, written) = buffer.withUnsafeMutableBufferPointer { destination -> (compression_status, Int) in
                    guard let base = destination.baseAddress else { return (COMPRESSION_STATUS_ERROR, 0) }
                    stream.pointee.dst_ptr = base
                    stream.pointee.dst_size = destination.count
                    let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    return (status, destination.count - stream.pointee.dst_size)
                }
                output.append(contentsOf: buffer[0 ..< written])
                if output.count > limit {
                    return (Data(output.prefix(limit)), .capped)
                }
                if status == COMPRESSION_STATUS_END {
                    return (output, stream.pointee.src_size == 0 ? .complete : .incompleteOrCorrupt)
                }
                let isStalled = written == 0 && stream.pointee.src_size == remaining
                if status != COMPRESSION_STATUS_OK || isStalled {
                    return output.isEmpty ? nil : (output, .incompleteOrCorrupt)
                }
            }
        }
    }
}
