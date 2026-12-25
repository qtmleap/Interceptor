//
//  TokenAndViewLogicTests.swift
//  InterceptorTests
//
//  Covers [UT-P1-1] token identity and expiry, [UT-P1-2] record selection,
//  [UT-P1-3] boundary inputs and [UT-P1-4] view logic.
//

import Foundation
@testable import Interceptor
@testable import Mudmouth
import Runestone
import SwiftData
import SwiftUI
import TreeSitterJSONRunestone
import XCTest

@MainActor
final class TokenAndViewLogicTests: XCTestCase {
    private let splatoon2 = "app.splatoon2.nintendo.net"
    private let splatoon3 = "api.lp1.av5ja.srv.nintendo.net"
    private let smash = "app.smashbros.nintendo.net"
    private let nookLink = "web.sd.lp1.acbaa.srv.nintendo.net"

    private func configure(
        _ record: Record,
        host: String,
        path: String = "/",
        capturedAt: Date = .now,
        headers: [String: String] = [:],
        body: Data? = nil,
    ) throws {
        record.capturedAt = capturedAt
        record.path = path
        record.request.host = host
        record.request.header = try JSONSerialization.data(withJSONObject: headers)
        record.response.data = body
    }

    private func record(host: String, headers: [String: String] = [:], body: Data? = nil) throws -> Record {
        let record = try XCTUnwrap(RecordGroup().records.first)
        try configure(record, host: host, headers: headers, body: body)
        return record
    }

    private func headers(cookie: String, gtoken: String? = nil) throws -> [String: String] {
        try ["Cookie": cookie, "X-GameWebToken": gtoken ?? TokenFixture.gameWebToken()]
    }

    private func insert(
        into fixture: TuberoseFixture,
        host: String,
        path: String = "/",
        capturedAt: Date,
        headers: [String: String],
        body: Data? = nil,
    ) throws {
        try fixture.insertGroup { records in
            try self.configure(
                XCTUnwrap(records.first),
                host: host,
                path: path,
                capturedAt: capturedAt,
                headers: headers,
                body: body,
            )
        }
    }

    // MARK: - [UT-P1-1] Identity and expiry

    func testTokenIdentityIsHostEvenWhenAudienceMatches() throws {
        let first = try TokenFixture.token(host: splatoon2)
        let second = try TokenFixture.token(host: smash)
        XCTAssertEqual(first.gtoken.payload.aud, second.gtoken.payload.aud)
        XCTAssertEqual(first.id, splatoon2)
        XCTAssertEqual(second.id, smash)
        XCTAssertNotEqual(first.id, second.id)
    }

    func testRefreshExpiryStartsAtCaptureAndRepeatedRefreshDoesNotWrite() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let capturedAt = Date(timeIntervalSince1970: 1_750_000_000)
        try fixture.insertSplatoon2Record(session: "fixture", capturedAt: capturedAt)
        let tuberose = fixture.makeTuberose()

        try await tuberose.refreshTokensFromRecords(in: fixture.context)
        let first = try XCTUnwrap(tuberose.tokens.first)
        XCTAssertEqual(first.expiresIn, capturedAt.addingTimeInterval(60 * 60 * 2))
        XCTAssertEqual(fixture.storage.writeCount, 1)

        try await tuberose.refreshTokensFromRecords(in: fixture.context)
        XCTAssertEqual(fixture.storage.writeCount, 1, "An unchanged token must not be rewritten")
        XCTAssertEqual(tuberose.tokens.map(\.expiresIn), [first.expiresIn])
        XCTAssertEqual(fixture.storage.local[splatoon2], first)
    }

    func testRefreshSkipsProcessedRecordsAndPicksUpNewerOnes() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let first = Date(timeIntervalSince1970: 1_750_000_000)
        try fixture.insertSplatoon2Record(session: "first", capturedAt: first)
        let tuberose = fixture.makeTuberose()
        try await tuberose.refreshTokensFromRecords(in: fixture.context)
        XCTAssertEqual(tuberose.lastProcessedRecordDate[splatoon2], first)

        // Changing the stored token shows whether the processed record is parsed again.
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "kept")
        try await tuberose.refreshTokensFromRecords(in: fixture.context)
        XCTAssertEqual(fixture.storage.local[splatoon2]?.accessToken, "kept")

        try fixture.insertSplatoon2Record(session: "second", capturedAt: first.addingTimeInterval(60))
        try await tuberose.refreshTokensFromRecords(in: fixture.context)
        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["second"])
    }

    // MARK: - [UT-P1-2] Record selection

    func testRefreshPicksNewestValidRecordPerTokenHost() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let now = Date.now
        func add(_ host: String, cookie: String, age: TimeInterval, gtoken: String? = nil) throws {
            try insert(
                into: fixture,
                host: host,
                capturedAt: now.addingTimeInterval(-age),
                headers: headers(cookie: cookie, gtoken: gtoken),
            )
        }
        // Insertion order differs from capture order on purpose.
        try add(splatoon2, cookie: "iksm_session=newest", age: 100)
        try add(splatoon2, cookie: "iksm_session=older", age: 300)
        try add(splatoon2, cookie: "iksm_session=malformed", age: 200, gtoken: "@@@@.@@@@.sig")
        // The newest record is malformed here, so the older valid one wins.
        try add(smash, cookie: "super_smash_session=malformed", age: 100, gtoken: "a.b")
        try add(smash, cookie: "super_smash_session=valid", age: 300)
        // Captured, but not a token host.
        try add(nookLink, cookie: "iksm_session=unrelated", age: 50)
        let tuberose = fixture.makeTuberose()

        try await tuberose.refreshTokensFromRecords(in: fixture.context)

        let tokens = Dictionary(uniqueKeysWithValues: tuberose.tokens.map { ($0.host, $0.accessToken) })
        XCTAssertEqual(tokens, [splatoon2: "newest", smash: "valid"])
        XCTAssertNil(fixture.storage.local[nookLink])
        XCTAssertEqual(fixture.storage.writeCount, 2)
    }

    func testMalformedRecordsDoNotEraseStoredToken() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let stored = try TokenFixture.token(host: splatoon2)
        fixture.storage.local[splatoon2] = stored
        try insert(
            into: fixture,
            host: splatoon2,
            capturedAt: .now,
            headers: headers(cookie: "iksm_session=broken", gtoken: "@@@@.@@@@.sig"),
        )
        let tuberose = fixture.makeTuberose()

        try await tuberose.refreshTokensFromRecords(in: fixture.context)

        XCTAssertEqual(tuberose.tokens, [stored])
        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertEqual(fixture.storage.deleteCount, 0)
    }

    /// 120 newer API calls push the token response out of the 50-record window.
    func testRefreshFindsTokenBehind120NewerRecords() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let now = Date.now
        let capturedAt = now.addingTimeInterval(-3_600)
        try insert(
            into: fixture,
            host: splatoon3,
            path: "/api/bullet_tokens",
            capturedAt: capturedAt,
            headers: headers(cookie: "_gtoken=\(TokenFixture.gameWebToken())"),
            body: JSONSerialization.data(withJSONObject: ["bulletToken": "buried"]),
        )
        var inserted = 0
        while inserted < 120 {
            try fixture.insertGroup { records in
                for record in records {
                    try configure(
                        record,
                        host: splatoon3,
                        path: "/api/graphql",
                        capturedAt: now.addingTimeInterval(-Double(inserted)),
                        body: Data("{}".utf8),
                    )
                    inserted += 1
                }
            }
        }
        XCTAssertGreaterThanOrEqual(try fixture.context.fetchCount(FetchDescriptor<Record>()), 121)
        let tuberose = fixture.makeTuberose()

        try await tuberose.refreshTokensFromRecords(in: fixture.context)

        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["buried"])
        XCTAssertEqual(tuberose.tokens.first?.expiresIn, capturedAt.addingTimeInterval(60 * 60 * 2))
    }

    // MARK: - [UT-P1-3] Boundary and Unicode inputs

    func testMalformedCookieHeadersProduceNoEntries() {
        XCTAssertNil([String: String]().cookies)
        for cookie in ["", "   ", ";;;", "novalue", "=orphan", "; = ;"] {
            XCTAssertEqual(["Cookie": cookie].cookies, [:], "Cookie: '\(cookie)'")
        }
        XCTAssertEqual(["Cookie": " novalue ;; 名前 = 値 ; =x; a=b=c "].cookies, ["名前": "値", "a": "b=c"])
    }

    func testBlankOrUnrelatedCookiesYieldNoToken() throws {
        for cookie in ["", "   ", ";;;", "novalue", "other=value"] {
            let record = try record(host: splatoon2, headers: headers(cookie: cookie))
            XCTAssertNil(try Tuberose.token(from: record), "Cookie: '\(cookie)'")
        }
    }

    func testMixedCaseDuplicateHeadersResolveDeterministically() throws {
        var duplicated = try headers(cookie: "iksm_session=canonical")
        duplicated["cookie"] = "iksm_session=lowercase"
        duplicated["x-gamewebtoken"] = "not-a-jwt"
        // Dictionary order changes between instances, so repeat the extraction.
        for _ in 0 ..< 20 {
            let token = try XCTUnwrap(Tuberose.token(from: record(host: splatoon2, headers: duplicated)))
            XCTAssertEqual(token.accessToken, "canonical")
        }
    }

    func testUnexpectedSplatoon3BodiesYieldNoToken() throws {
        let headers = try headers(cookie: "_gtoken=\(TokenFixture.gameWebToken())")
        let bodies = ["[1,2,3]", "{}", #"{"lang":"ja-JP"}"#, #"{"bulletToken":null}"#, #"{"bulletToken":123}"#]
        for body in bodies {
            let record = try record(host: splatoon3, headers: headers, body: Data(body.utf8))
            XCTAssertNil(try Tuberose.token(from: record), "Body: \(body)")
        }
        XCTAssertNil(try Tuberose.token(from: record(host: splatoon3, headers: headers)), "Missing body")
    }

    func testUnicodeHeaderAndTokenValuesArePreserved() throws {
        var headers = try headers(cookie: "表示名=イカ🦑; iksm_session=セッション値")
        headers["X-Memo"] = "日本語ヘッダー 👨‍👩‍👧"
        let record = try record(host: splatoon2, headers: headers)
        XCTAssertEqual(try Tuberose.token(from: record)?.accessToken, "セッション値")
        XCTAssertEqual(record.request.headers.values.value(forKey: "X-Memo"), "日本語ヘッダー 👨‍👩‍👧")
    }

    func testInvalidBase64URLSegmentsThrow() throws {
        let segments = try TokenFixture.gameWebToken().split(separator: ".").map(String.init)
        let (header, payload) = (segments[0], segments[1])
        let invalid = [
            "a+b/.\(payload).sig", // Standard base64 alphabet
            "\(header)=.\(payload).sig", // Padding is not allowed
            "abcde.\(payload).sig", // Impossible length
            "日本語.\(payload).sig",
            "\(header).e30.sig", // Valid encoding, missing claims
            "\(header).\(payload).",
            "\(header).\(payload)",
        ]
        for gtoken in invalid {
            let record = try record(host: splatoon2, headers: headers(cookie: "iksm_session=fixture", gtoken: gtoken))
            XCTAssertThrowsError(try Tuberose.token(from: record), gtoken)
        }
    }

    // MARK: - [UT-P1-4] View logic

    func testSensitiveParameterKeysAreMatchedCaseInsensitively() {
        for key in ["Authorization", "COOKIE", "Set-Cookie", "X-GameWebToken", "_gtoken", "iksm_session",
                    "super_smash_session", "x-api-key", "Proxy-Authorization"]
        {
            XCTAssertTrue(ParameterRow.isSensitive(key: key), key)
        }
        for key in ["Content-Type", "User-Agent", "cookie2", "x-authorization-hint", ""] {
            XCTAssertFalse(ParameterRow.isSensitive(key: key), key)
        }
    }

    func testRecordsViewSortsNewestFirstWithIDTieBreaker() throws {
        let fixture = try TuberoseFixture(testCase: self)
        let now = Date.now
        let ids = try (1 ... 4).map { try XCTUnwrap(UUID(uuidString: "00000000-0000-0000-0000-00000000000\($0)")) }
        let group = try fixture.insertGroup { records in
            XCTAssertEqual(records.count, 4)
            // IDs 1, 3 and 2 share a timestamp; 4 is the oldest despite having the largest ID.
            for (record, (id, age)) in zip(records, [(ids[0], 0.0), (ids[2], 0), (ids[3], 60), (ids[1], 0)]) {
                record.id = id
                record.capturedAt = now.addingTimeInterval(-age)
            }
        }
        let displayed = try RecordsView.sortedRecords(RecordSummary.load(host: group.host, in: fixture.container))
        XCTAssertEqual(displayed.map(\.id), [ids[2], ids[1], ids[0], ids[3]])
    }

    func testTextViewControllerRendersLatestText() async throws {
        let controller = TextViewController(text: #"{"value":"old"}"#, language: .json)
        controller.loadViewIfNeeded()
        let textView = try XCTUnwrap(controller.view.subviews.lazy.compactMap { $0 as? TextView }.first)

        let latest = #"{"value":"最新"}"#
        controller.update(text: #"{"value":"superseded"}"#, language: .json)
        controller.update(text: latest, language: .json)

        let isRendered = try await waitUntil { textView.text == latest }
        XCTAssertTrue(isRendered, "Displayed: \(textView.text)")
    }

    func testTextViewControllerIsReleasedAfterUpdate() async throws {
        weak var released: TextViewController?
        autoreleasepool {
            let controller = TextViewController(text: "{}", language: .json)
            controller.loadViewIfNeeded()
            controller.update(text: #"{"key":"value"}"#, language: .json)
            released = controller
            XCTAssertNotNil(released)
        }
        // Checked before yielding: the render task has not run yet, so a strong capture would still be holding on.
        XCTAssertNil(released, "A pending render must not keep the controller alive")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(released, "Rendering after release must be harmless")
    }
}

private extension TokenAndViewLogicTests {
    /// Polls because rendering and task teardown finish asynchronously.
    func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws -> Bool {
        let deadline = Date.now.addingTimeInterval(timeout)
        while !condition() {
            guard Date.now < deadline else {
                return false
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        return true
    }
}
