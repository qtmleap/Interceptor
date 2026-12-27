@testable import AutomationCore
import XCTest

/// Optional schema-2 `outbound` declarations and exact HTTP intent validation (no networking).
final class PluginOutboundTests: XCTestCase {
    private static let match = #"{"hosts":["api.example.com"],"methods":["GET"],"path":{"kind":"exact","value":"/credentials"},"hooks":{"response":{"onEnter":"selected.js"}}}"#
    private static let read = #"{"metadata":["host"],"headers":[],"queryKeys":[],"body":{"mode":"json"}}"#
    private static let write = #"{"requestBody":false,"responseBody":false}"#
    private static let profile = #"{"url":"https://api.example.com/v1/profile","method":"GET","headers":["authorization","cookie"]}"#

    private func package(outbound: String? = #"{"profile":\#(profile)}"#, schema: String = "2") -> Data {
        var fields = [
            #""schemaVersion":\#(schema)"#, #""id":"\#(pluginID)""#, #""name":"Hook""#, #""version":"1.0.0""#,
            #""matches":[\#(Self.match)]"#, #""read":\#(Self.read)"#, #""write":\#(Self.write)"#,
            #""settings":{}"#, #""endpointBindings":["alert"]"#,
        ]
        if let outbound { fields.append(#""outbound":\#(outbound)"#) }
        return Data(#"{"manifest":{\#(fields.joined(separator: ","))},"sourceFiles":{"selected.js":"Interceptor.attach({response:{onEnter(){}}});"}}"#.utf8)
    }

    private func decl(url: String = "https://api.example.com/v1/profile", headers: String = #"["authorization"]"#, method: String = "GET", extra: String = "") -> String {
        #"{"profile":{"url":"\#(url)","method":"\#(method)","headers":\#(headers)\#(extra)}}"#
    }

    private func manifest(_ outbound: String? = nil) throws -> PluginManifest {
        try PluginPackage.validate(package(outbound: outbound ?? #"{"profile":\#(Self.profile)}"#)).manifest
    }

    private func rejects(_ outbound: String, line: UInt = #line) {
        try assertThrows(.invalidManifest, PluginPackage.validate(package(outbound: outbound)), line: line)
    }

    private func accepts(_ outbound: String, line: UInt = #line) {
        XCTAssertNoThrow(try PluginPackage.validate(package(outbound: outbound)), line: line)
    }

    private func action(binding: String = "profile", headers: String = #"{"authorization":"Bearer abc"}"#, extra: String = "") -> JSONValue {
        try! JSONValue(parsing: Data(#"{"type":"http","binding":"\#(binding)","headers":\#(headers)\#(extra)}"#.utf8))
    }

    func testOutboundIsOptionalAndSchemaTwoOnly() throws {
        XCTAssertEqual(try manifest().outbound["profile"],
                       PluginOutboundEndpoint(url: "https://api.example.com/v1/profile", method: "GET", headers: ["authorization", "cookie"]))
        XCTAssertTrue(try PluginPackage.validate(package(outbound: nil)).manifest.outbound.isEmpty)
        XCTAssertNoThrow(try PluginPackage.validate(package(outbound: "{}")))
        let v1 = Data(#"{"manifest":\#(manifestJSON(extra: #","outbound":{}"#)),"source":"function onRequest(){return {actions:[]}}"}"#.utf8)
        try assertThrows(.invalidManifest, PluginPackage.validate(v1))
    }

    func testFetchPermissionMatchesDeclaredSchemeHostPortAndMethod() throws {
        let upload = #"{"url":"https://upload.example.com/v1","method":"POST","headers":[]}"#
        let manifest = try manifest(#"{"profile":\#(Self.profile),"upload":\#(upload)}"#)
        XCTAssertTrue(manifest.permitsFetch(method: "GET", url: "https://api.example.com/v1/profile"))
        XCTAssertTrue(manifest.permitsFetch(method: "GET", url: "https://api.example.com/another/path"), "paths are not restricted")
        XCTAssertTrue(manifest.permitsFetch(method: "POST", url: "https://upload.example.com/v1"))
        for (method, url) in [
            ("POST", "https://api.example.com/v1/profile"), ("GET", "https://upload.example.com/v1"),
            ("PUT", "https://upload.example.com/v1"), ("GET", "https://evil.example.com/v1/profile"),
            ("GET", "https://api.example.com.evil.example/v1/profile"), ("GET", "https://sub.api.example.com/v1/profile"),
            ("GET", "http://api.example.com/v1/profile"), ("GET", "https://api.example.com:8443/v1/profile"),
            ("GET", "https://api.example.com@evil.example.com/v1/profile"),
        ] {
            XCTAssertFalse(manifest.permitsFetch(method: method, url: url), "\(method) \(url)")
        }
        XCTAssertFalse(try PluginPackage.validate(package(outbound: nil)).manifest
            .permitsFetch(method: "GET", url: "https://api.example.com/v1/profile"))
    }

    func testSendIntentsRequireAGetDeclaration() throws {
        let manifest = try manifest(decl(method: "POST"))
        XCTAssertThrowsError(try PluginOutboundIntent.validating(action(), manifest: manifest)) { error in
            XCTAssertEqual(error as? PluginOutboundIntentError, .unsupportedMethod)
        }
    }

    func testEndpointDerivedParts() throws {
        let e = try XCTUnwrap(try manifest().outbound["profile"])
        XCTAssertEqual(e.host, "api.example.com")
        XCTAssertEqual(e.path, "/v1/profile")
    }

    func testDeclarationShapeIsStrict() {
        accepts(decl())
        accepts(decl(headers: "[]"))
        rejects(decl(extra: #","body":""#))
        accepts(decl(method: "POST"))
        accepts(decl(method: "PUT"))
        rejects(decl(method: "DELETE"))
        rejects(decl(method: "get"))
        rejects(decl(method: "post"))
        rejects(#"{"profile":{"url":"https://api.example.com/","method":"GET"}}"#)
        rejects(#"{"profile":{"url":"https://api.example.com/","headers":[]}}"#)
        rejects(#"{"profile":"https://api.example.com/"}"#)
        rejects(#"[]"#)
    }

    func testBindingKeysUseExistingGrammarIndependentOfLegacyBindings() {
        let e = #"{"url":"https://api.example.com/","method":"GET","headers":[]}"#
        accepts("{" + ["a", "b", "c", "d"].map { #""\#($0)":\#(e)"# }.joined(separator: ",") + "}")
        rejects("{" + ["a", "b", "c", "d", "e"].map { #""\#($0)":\#(e)"# }.joined(separator: ",") + "}")
        accepts(#"{"\#(String(repeating: "a", count: 32))":\#(e)}"#)
        rejects(#"{"\#(String(repeating: "a", count: 33))":\#(e)}"#)
        rejects(#"{"1bad":\#(e)}"#)
        rejects(#"{"bad-name":\#(e)}"#)
        rejects(#"{"":\#(e)}"#)
    }

    func testURLGrammar() {
        accepts(decl(url: "https://api.example.com/"))
        accepts(decl(url: "https://a.b.example.com/p%2Fq/r"))
        accepts(decl(url: "https://api.example.com//"))
        for bad in [
            "http://api.example.com/", "https://api.example.com", "https://API.example.com/", "https://api.example.com:443/",
            "https://api.example.com:8443/", "https://user@api.example.com/", "https://user:pw@api.example.com/",
            "https://api.example.com/?q=1", "https://api.example.com/#f", "https://127.0.0.1/", "https://[::1]/",
            "https://localhost/", "https://example/", "https://printer.local/", "https://api.example.com./",
            "https://api.example.com/a b", "https://api.example.com/a%zz", "https://api.example.com/a%", "https://api.example.com/a%0d%0a",
            "https://api.example.com/a%00", "https://api.example.com/a%5cb", "https://api.example.com/a\\b", "https://api.example.com/\u{e9}",
            "https://api.example.com/a\\r\\nb", "https://api.example.com/a\\tb", "//api.example.com/",
            "https://-a.example.com/", "https://a..example.com/", "https://1.2.3.4/", "https://0x7f.1/", "https://xn--a.example.com./",
        ] {
            rejects(decl(url: bad))
        }
    }

    func testURLLengthBounds() {
        let prefix = "https://api.example.com"
        accepts(decl(url: prefix + "/" + String(repeating: "a", count: 1023)))
        rejects(decl(url: prefix + "/" + String(repeating: "a", count: 1024)))
        let labels = (0 ..< 4).map { _ in String(repeating: "a", count: 59) }.joined(separator: ".")
        accepts(decl(url: "https://\(labels).example.com/" + String(repeating: "a", count: 1023)))
    }

    func testURLGrammarMatchesEncodedPathsAndDNSLabelPolicy() {
        accepts(decl(url: "https://api.example.1a/%E6%97%A5%E6%9C%AC%E8%AA%9E"))
        accepts(decl(url: "https://api.example.com/%80"))
        rejects(decl(url: "https://api.example.123/"))
    }

    func testHeaderNameRules() {
        accepts(decl(headers: #"["authorization","cookie","x-api-key","x_a","a1","!#$%&'*+-.^_`|~"]"#))
        accepts(decl(headers: "[" + (0 ..< 8).map { #""h\#($0)""# }.joined(separator: ",") + "]"))
        rejects(decl(headers: "[" + (0 ..< 9).map { #""h\#($0)""# }.joined(separator: ",") + "]"))
        rejects(decl(headers: #"["a","a"]"#))
        rejects(decl(headers: #"["Authorization"]"#))
        rejects(decl(headers: #"[""]"#))
        rejects(decl(headers: #"["a b"]"#))
        rejects(decl(headers: #"["a:b"]"#))
        rejects(decl(headers: #"[":authority"]"#))
        rejects(decl(headers: #"["\#(String(repeating: "a", count: 129))"]"#))
        accepts(decl(headers: #"["\#(String(repeating: "a", count: 128))"]"#))
        rejects(decl(headers: "[1]"))
        for denied in ["host", "content-length", "transfer-encoding", "connection", "upgrade", "te", "trailer", "expect",
                       "keep-alive", "set-cookie", "proxy-authorization", "proxy-x", "proxy-connection"]
        {
            rejects(decl(headers: #"["\#(denied)"]"#))
        }
    }

    func testPolicyConstantsAndHeaderHelper() {
        XCTAssertEqual(PluginOutboundPolicy.maxURLBytes, 2048)
        XCTAssertEqual(PluginOutboundPolicy.maxPathBytes, 1024)
        XCTAssertEqual(PluginOutboundPolicy.maxBindingNameBytes, 32)
        XCTAssertEqual(PluginOutboundPolicy.maxDeclaredHeaders, 8)
        XCTAssertEqual(PluginOutboundPolicy.maxHeaderNameBytes, 128)
        XCTAssertEqual(PluginOutboundPolicy.maxHeaderValueBytes, 4096)
        XCTAssertEqual(PluginOutboundPolicy.maxTotalHeaderValueBytes, 8192)
        XCTAssertTrue(PluginOutboundPolicy.isAllowedHeaderName("authorization"))
        XCTAssertFalse(PluginOutboundPolicy.isAllowedHeaderName("Authorization"))
        XCTAssertFalse(PluginOutboundPolicy.isAllowedHeaderName("host"))
        XCTAssertFalse(PluginOutboundPolicy.isAllowedHeaderName("proxy-authorization"))
        XCTAssertTrue(PluginOutboundPolicy.isAllowedHeaderValue("Bearer a\tb ~"))
        XCTAssertFalse(PluginOutboundPolicy.isAllowedHeaderValue("a\r\nb"))
        XCTAssertFalse(PluginOutboundPolicy.isAllowedHeaderValue("a\u{7f}"))
        XCTAssertFalse(PluginOutboundPolicy.isAllowedHeaderValue("\u{e9}"))
    }

    func testValidIntent() throws {
        let m = try manifest()
        let i = try PluginOutboundIntent.validating(action(headers: #"{"authorization":"Bearer abc","cookie":"s=1; t=2"}"#), manifest: m)
        XCTAssertEqual(i.binding, "profile")
        XCTAssertEqual(i.endpoint, m.outbound["profile"])
        XCTAssertEqual(i.headers, ["authorization": "Bearer abc", "cookie": "s=1; t=2"])
        XCTAssertEqual(try PluginOutboundIntent.validating(action(headers: "{}"), manifest: m).headers, [:])
        XCTAssertEqual(try PluginOutboundIntent.validating(action(headers: #"{"authorization":""}"#), manifest: m).headers, ["authorization": ""])
    }

    func testIntentRejections() throws {
        let m = try manifest()
        func bad(_ a: JSONValue, _ e: PluginOutboundIntentError, line: UInt = #line) {
            XCTAssertThrowsError(try PluginOutboundIntent.validating(a, manifest: m), line: line) { XCTAssertEqual($0 as? PluginOutboundIntentError, e, line: line) }
        }
        bad(action(extra: #","method":"GET""#), .malformed)
        bad(action(extra: #","url":"https://evil.example/""#), .malformed)
        try bad(JSONValue(parsing: Data(#"{"type":"http","binding":"profile"}"#.utf8)), .malformed)
        try bad(JSONValue(parsing: Data(#"{"type":"http","headers":{}}"#.utf8)), .malformed)
        try bad(JSONValue(parsing: Data(#"{"type":"webhook","binding":"profile","headers":{}}"#.utf8)), .malformed)
        try bad(JSONValue(parsing: Data(#"{"type":"http","binding":1,"headers":{}}"#.utf8)), .malformed)
        try bad(JSONValue(parsing: Data(#"{"type":"http","binding":"profile","headers":[]}"#.utf8)), .malformed)
        try bad(JSONValue(parsing: Data(#"[]"#.utf8)), .malformed)
        bad(action(binding: "other"), .unknownBinding)
        bad(action(binding: "alert"), .unknownBinding)
        bad(action(headers: #"{"x-other":"1"}"#), .undeclaredHeader)
        bad(action(headers: #"{"Authorization":"1"}"#), .undeclaredHeader)
        bad(action(headers: #"{"authorization":1}"#), .malformed)
        bad(action(headers: #"{"authorization":"a\r\nb: c"}"#), .invalidHeaderValue)
        bad(action(headers: #"{"authorization":"a\u0000b"}"#), .invalidHeaderValue)
        bad(action(headers: #"{"authorization":"é"}"#), .invalidHeaderValue)
    }

    func testIntentValueCaps() throws {
        let m = try manifest()
        let ok = String(repeating: "a", count: 4096)
        XCTAssertNoThrow(try PluginOutboundIntent.validating(action(headers: #"{"authorization":"\#(ok)","cookie":"\#(ok)"}"#), manifest: m))
        XCTAssertThrowsError(try PluginOutboundIntent.validating(action(headers: #"{"authorization":"\#(ok)a"}"#), manifest: m)) {
            XCTAssertEqual($0 as? PluginOutboundIntentError, .limitExceeded)
        }
        // Sum cap: declare three headers so 3 x 4096 > 8192.
        let three = try manifest(decl(headers: #"["a","b","c"]"#))
        XCTAssertThrowsError(try PluginOutboundIntent.validating(action(headers: #"{"a":"\#(ok)","b":"\#(ok)","c":"x"}"#), manifest: three)) {
            XCTAssertEqual($0 as? PluginOutboundIntentError, .limitExceeded)
        }
    }

    func testOutboundDoesNotChangeEndpointBindings() throws {
        XCTAssertEqual(try manifest().endpointBindings, ["alert"])
    }
}
