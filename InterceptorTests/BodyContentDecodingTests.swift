//
//  BodyContentDecodingTests.swift
//  InterceptorTests
//
//  Bounded decoding of captured bodies.
//

import Compression
import Foundation
@testable import Interceptor
import XCTest
import zlib

@MainActor
final class BodyContentDecodingTests: XCTestCase {
    private let json = Data(#"{"value":"テスト"}"#.utf8)

    private func compress(_ data: Data, _ algorithm: compression_algorithm) throws -> Data {
        var output = [UInt8](repeating: 0, count: data.count + 4_096)
        let written = data.withUnsafeBytes { raw -> Int in
            guard let source = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(&output, output.count, source, data.count, nil, algorithm)
        }
        XCTAssertGreaterThan(written, 0)
        return Data(output.prefix(written))
    }

    private func gzip(_ data: Data) throws -> Data {
        let checksum = data.withUnsafeBytes { crc32(0, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        let trailer = [UInt32(truncatingIfNeeded: checksum), UInt32(truncatingIfNeeded: data.count)]
            .flatMap { value in (0 ..< 4).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) } }
        return try Data([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0, 0x03]) + compress(data, COMPRESSION_ZLIB) + Data(trailer)
    }

    /// `deflate` as HTTP means it: the raw stream in a zlib wrapper.
    private func zlibWrapped(_ data: Data) throws -> Data {
        let checksum = data.withUnsafeBytes { adler32(1, $0.bindMemory(to: Bytef.self).baseAddress, uInt($0.count)) }
        let trailer = (0 ..< 4).reversed().map { UInt8(truncatingIfNeeded: checksum >> ($0 * 8)) }
        return try Data([0x78, 0x9C]) + compress(data, COMPRESSION_ZLIB) + Data(trailer)
    }

    func testDecodesEverySupportedEncoding() throws {
        let raw = try compress(json, COMPRESSION_ZLIB)
        let bodies: [(String?, Data)] = try [
            ("br", compress(json, COMPRESSION_BROTLI)),
            ("deflate", raw),
            ("deflate", zlibWrapped(json)),
            ("gzip", gzip(json)),
            (nil, gzip(json)),
            ("gzip, br", compress(gzip(json), COMPRESSION_BROTLI)),
            ("identity", json),
        ]
        for (encoding, body) in bodies {
            let content = BodyContent(data: body, contentEncoding: encoding)
            XCTAssertTrue(content.isJSON, encoding ?? "none")
            XCTAssertTrue(content.text.contains("テスト"), encoding ?? "none")
            XCTAssertFalse(content.isPreviewLimited)
        }
    }

    func testDecodedOutputIsCapped() throws {
        let limit = BodyContent.maxDecompressedBytes
        let expanded = Data(repeating: UInt8(ascii: "a"), count: limit + 1_000)
        for (encoding, body) in try [("br", compress(expanded, COMPRESSION_BROTLI)), ("deflate", compress(expanded, COMPRESSION_ZLIB))] {
            XCTAssertEqual(
                BodyDecoder.decode(body, contentEncoding: encoding, limit: limit),
                .decoded(Data(expanded.prefix(limit)), status: .capped), encoding,
            )
            XCTAssertTrue(BodyContent(data: body, contentEncoding: encoding).isPreviewLimited, encoding)
        }
    }

    func testOutputOfExactlyTheLimitIsNotReportedAsCapped() throws {
        let data = Data(repeating: UInt8(ascii: "a"), count: 100_000)
        XCTAssertEqual(
            try BodyDecoder.decode(compress(data, COMPRESSION_ZLIB), contentEncoding: "deflate", limit: data.count),
            .decoded(data, status: .complete),
        )
    }

    func testTruncatedStreamShowsWhatCouldBeDecoded() throws {
        let text = Data((0 ..< 20_000).map { "line \($0)\n" }.joined().utf8)
        let compressed = try gzip(text)
        let content = BodyContent(data: compressed.prefix(compressed.count / 2), contentEncoding: "gzip")
        XCTAssertFalse(content.isUnavailable)
        XCTAssertTrue(content.isIncomplete)
        XCTAssertTrue(content.text.hasPrefix("line 0\n"))
    }

    func testCorruptOrCutOffStreamsNeverLookComplete() throws {
        let text = Data((0 ..< 2_000).map { "line \($0)\n" }.joined().utf8)
        let member = try gzip(text)
        var badChecksum = member
        badChecksum[badChecksum.count - 8] ^= 0xFF
        let brotli = try compress(text, COMPRESSION_BROTLI)
        let bodies: [(String, Data)] = try [
            ("gzip", member.dropLast(4)),
            ("gzip", badChecksum),
            ("gzip", member + Data("junk".utf8)),
            ("gzip", member + member.prefix(member.count / 2)),
            ("deflate", zlibWrapped(text).dropLast(2)),
            ("br", brotli + Data("junk".utf8)),
        ]
        for (index, (encoding, body)) in bodies.enumerated() {
            guard case let .decoded(output, status) = BodyDecoder.decode(body, contentEncoding: encoding, limit: 1 << 20) else {
                XCTFail("Case \(index) should still show what was decoded")
                continue
            }
            XCTAssertEqual(status, .incompleteOrCorrupt, "Case \(index)")
            XCTAssertTrue(output.starts(with: Data("line 0\n".utf8)), "Case \(index)")
            XCTAssertTrue(BodyContent(data: body, contentEncoding: encoding).isIncomplete, "Case \(index)")
        }
    }

    func testEveryGzipMemberIsDecoded() throws {
        let first = try gzip(Data("first ".utf8))
        let second = try gzip(Data("second".utf8))
        for body in [first + second, first + second + Data(count: 16)] {
            XCTAssertEqual(
                BodyDecoder.decode(body, contentEncoding: "gzip", limit: 1_024),
                .decoded(Data("first second".utf8), status: .complete),
            )
        }
        XCTAssertEqual(
            BodyDecoder.decode(first + second, contentEncoding: "gzip", limit: 6),
            .decoded(Data("first ".utf8), status: .capped),
        )
    }

    func testJSONIsIndentedWithoutRewritingValues() {
        let source = #"{"b":0.1,"a":12345678901234567890123,"b":1.50e+3,"url":"https:\/\/example.com","e":{}}"#
        let content = BodyContent(data: Data(source.utf8))
        XCTAssertTrue(content.isJSON)
        XCTAssertEqual(content.text, """
        {
          "b": 0.1,
          "a": 12345678901234567890123,
          "b": 1.50e+3,
          "url": "https:\\/\\/example.com",
          "e": {}
        }
        """.replacingOccurrences(of: #"\\/"#, with: #"\/"#))
    }

    /// Nested within the parser's depth limit, every element gets its own deeply indented line.
    func testDeeplyNestedJSONStopsAtTheBudgetInsteadOfExpanding() {
        let limit = BodyContent.jsonHighlightByteLimit
        let depth = 100
        let elements = Array(repeating: "1", count: 100_000).joined(separator: ",")
        let source = String(repeating: "[", count: depth) + elements + String(repeating: "]", count: depth)
        XCTAssertLessThan(source.utf8.count, limit, "Only the expansion is over the budget")

        let (output, isComplete) = JSONPrettyPrinter.layout(Array(source.utf8), maxBytes: limit)

        XCTAssertFalse(isComplete)
        XCTAssertLessThanOrEqual(output.count, limit)
        // Some slack for the allocator rounding up.
        XCTAssertLessThan(output.capacity, limit + limit / 8, "Nothing near the expanded size is allocated")
        XCTAssertNil(JSONPrettyPrinter.formatLossless(Data(source.utf8), maxBytes: limit))
        XCTAssertEqual(JSONPrettyPrinter.format(source, maxBytes: limit, objectOnly: false), source)
        let content = BodyContent(data: Data(source.utf8))
        XCTAssertFalse(content.isJSON)
        XCTAssertEqual(content.text, source)
    }

    func testMalformedJSONIsShownAsSent() {
        let deep = String(repeating: "[", count: 1_000) + String(repeating: "]", count: 1_000)
        for source in ["{\"a\":1,}", "[01]", "{\"a\"}", "[1] [2]", "{\"a\":\"\\q\"}", "[", "42", deep] {
            let content = BodyContent(data: Data(source.utf8))
            XCTAssertFalse(content.isJSON, source)
            XCTAssertEqual(content.text, source)
        }
    }

    func testUnsupportedEncodingShowsALabelInsteadOfBytes() {
        let content = BodyContent(data: Data([0x28, 0xB5, 0x2F, 0xFD, 0x00]), contentEncoding: "zstd")
        XCTAssertTrue(content.isUnavailable)
        XCTAssertFalse(content.isJSON)
        XCTAssertEqual(content.text, String.localizedStringWithFormat(String(localized: "BODY_UNSUPPORTED_ENCODING"), "zstd"))
    }

    func testAlreadyDecodedBodyIsShownAsIs() {
        for body in [json, Data("[1,2,3]".utf8), Data("key=value&other=テスト".utf8), Data("k".utf8)] {
            for encoding in ["br", "deflate", "gzip"] {
                XCTAssertEqual(
                    BodyDecoder.decode(body, contentEncoding: encoding, limit: 1_024),
                    .decoded(body, status: .complete), encoding,
                )
            }
        }
        XCTAssertTrue(BodyContent(data: json, contentEncoding: "deflate").isJSON)
    }
}
