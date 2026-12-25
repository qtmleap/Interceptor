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

    /// Trailing checksums are not verified, so zeros stand in for them.
    private func gzip(_ data: Data) throws -> Data {
        try Data([0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0, 0x03]) + compress(data, COMPRESSION_ZLIB) + Data(count: 8)
    }

    func testDecodesEverySupportedEncoding() throws {
        let raw = try compress(json, COMPRESSION_ZLIB)
        let bodies: [(String?, Data)] = try [
            ("br", compress(json, COMPRESSION_BROTLI)),
            ("deflate", raw),
            ("deflate", Data([0x78, 0x9C]) + raw + Data(count: 4)),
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
                .decoded(Data(expanded.prefix(limit)), isCapped: true), encoding,
            )
            XCTAssertTrue(BodyContent(data: body, contentEncoding: encoding).isPreviewLimited, encoding)
        }
    }

    func testOutputOfExactlyTheLimitIsNotReportedAsCapped() throws {
        let data = Data(repeating: UInt8(ascii: "a"), count: 100_000)
        XCTAssertEqual(
            try BodyDecoder.decode(compress(data, COMPRESSION_ZLIB), contentEncoding: "deflate", limit: data.count),
            .decoded(data, isCapped: false),
        )
    }

    func testTruncatedStreamShowsWhatCouldBeDecoded() throws {
        let text = Data((0 ..< 20_000).map { "line \($0)\n" }.joined().utf8)
        let compressed = try gzip(text)
        let content = BodyContent(data: compressed.prefix(compressed.count / 2), contentEncoding: "gzip")
        XCTAssertFalse(content.isUnavailable)
        XCTAssertTrue(content.text.hasPrefix("line 0\n"))
    }

    func testUnsupportedEncodingShowsALabelInsteadOfBytes() {
        let content = BodyContent(data: Data([0x28, 0xB5, 0x2F, 0xFD, 0x00]), contentEncoding: "zstd")
        XCTAssertTrue(content.isUnavailable)
        XCTAssertFalse(content.isJSON)
        XCTAssertEqual(content.text, String.localizedStringWithFormat(String(localized: "BODY_UNSUPPORTED_ENCODING"), "zstd"))
    }

    func testAlreadyDecodedBodyIsShownAsIs() {
        for encoding in ["br", "deflate", "gzip"] {
            let content = BodyContent(data: json, contentEncoding: encoding)
            XCTAssertTrue(content.isJSON, encoding)
        }
    }
}
