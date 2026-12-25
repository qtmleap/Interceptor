import Compression
import Foundation

/// Undoes `Content-Encoding` for display with a hard output cap.
enum BodyDecoder {
    enum Output: Equatable {
        /// `isCapped` marks output cut off at the limit.
        case decoded(Data, isCapped: Bool)
        case unsupported(String)
        case failed(String)
    }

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
        var isCapped = false
        // Encodings are listed in the order they were applied.
        for encoding in encodings.reversed() where !current.isEmpty {
            let result: (data: Data, isCapped: Bool)?
            switch encoding {
                case "br":
                    result = inflate(current, algorithm: COMPRESSION_BROTLI, limit: limit)
                case "deflate":
                    // HTTP `deflate` is usually zlib wrapped, but some servers send the raw stream.
                    let payload = hasZlibHeader(current) ? current.dropFirst(2) : current
                    result = inflate(Data(payload), algorithm: COMPRESSION_ZLIB, limit: limit)
                default:
                    // A gzip header over plain bytes means the body was already decoded.
                    guard isGzip(current) else { continue }
                    result = gzipPayload(current).flatMap { inflate($0, algorithm: COMPRESSION_ZLIB, limit: limit) }
            }
            if let result {
                current = result.data
                isCapped = isCapped || result.isCapped
            } else if !isPlainText(current) {
                return .failed(encoding)
            }
        }
        if current.count > limit {
            return .decoded(Data(current.prefix(limit)), isCapped: true)
        }
        return .decoded(current, isCapped: isCapped)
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

    /// The raw deflate stream after the gzip member header.
    private static func gzipPayload(_ data: Data) -> Data? {
        let bytes = [UInt8](data)
        guard bytes.count > 10, bytes[2] == 8 else { return nil }
        let flags = bytes[3]
        var offset = 10
        if flags & 0x04 != 0 {
            guard bytes.count > offset + 1 else { return nil }
            offset += 2 + Int(bytes[offset]) + Int(bytes[offset + 1]) << 8
        }
        // The file name and the comment are NUL terminated.
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {
            guard offset < bytes.count, let end = bytes[offset...].firstIndex(of: 0) else { return nil }
            offset = end + 1
        }
        if flags & 0x02 != 0 {
            offset += 2
        }
        return offset < bytes.count ? Data(bytes[offset...]) : nil
    }

    /// `nil` when nothing could be decoded. Truncated input yields the part that could be.
    private static func inflate(_ input: Data, algorithm: compression_algorithm, limit: Int) -> (data: Data, isCapped: Bool)? {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, algorithm) == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(stream) }
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        var output = Data()
        return input.withUnsafeBytes { raw -> (data: Data, isCapped: Bool)? in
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
                    return (Data(output.prefix(limit)), true)
                }
                if status == COMPRESSION_STATUS_END {
                    return (output, false)
                }
                let isStalled = written == 0 && stream.pointee.src_size == remaining
                if status != COMPRESSION_STATUS_OK || isStalled {
                    return output.isEmpty ? nil : (output, false)
                }
            }
        }
    }
}
