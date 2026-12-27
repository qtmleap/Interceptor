//
//  HTTPPluginDestinationPolicyTests.swift
//  InterceptorTests
//
//  Which resolved addresses a plugin may reach, including those a NAT64 network synthesizes.
//

@testable import Interceptor
import NIOCore
import XCTest

final class HTTPPluginDestinationPolicyTests: XCTestCase {
    func testAWellKnownNAT64AddressIsJudgedByTheIPv4AddressItEmbeds() {
        // 8.8.8.8 and 93.184.216.34.
        for address in ["64:ff9b::808:808", "64:ff9b::8.8.8.8", "64:ff9b::5db8:d822"] {
            XCTAssertTrue(HTTPPluginPublicAddress.isAllowed(address), address)
        }
        for address in [
            // 10.0.0.1, 127.0.0.1, 169.254.169.254, 172.16.0.1, 192.168.0.1, 100.64.0.1, 0.0.0.0 and 224.0.0.1.
            "64:ff9b::a00:1", "64:ff9b::7f00:1", "64:ff9b::a9fe:a9fe", "64:ff9b::ac10:1", "64:ff9b::c0a8:1",
            "64:ff9b::6440:1", "64:ff9b::", "64:ff9b::e000:1",
            // The local-use prefix, and addresses outside the /96.
            "64:ff9b:1::808:808", "64:ff9b::1:808:808", "64:ff9b:0:0:1::808:808",
        ] {
            XCTAssertFalse(HTTPPluginPublicAddress.isAllowed(address), address)
        }
    }

    func testADisallowedAnswerIsSkippedForALaterAllowedOne() async throws {
        let resolved = try await HTTPPluginDNSLookup(host: "api.example.com").resolve {
            $0.received(literal: "10.0.0.1")
            $0.received(literal: "93.184.216.34")
        }

        XCTAssertEqual(resolved.ipAddress, "93.184.216.34")
        XCTAssertEqual(resolved.port, 443)
    }

    func testALookupWithOnlyDisallowedAnswersIsBlockedOnceTheSettleWindowEnds() async {
        let lookup = HTTPPluginDNSLookup(host: "api.example.com", settleWindow: .milliseconds(100))
        do {
            let resolved = try await lookup.resolve {
                $0.received(literal: "10.0.0.1")
                $0.received(literal: "fe80::1%en0")
                $0.received(literal: "64:ff9b::7f00:1")
            }
            XCTFail("resolved to \(resolved)")
        } catch {
            XCTAssertEqual(error as? HTTPPluginDNSLookup.Failure, .blockedDestination)
        }
    }
}
