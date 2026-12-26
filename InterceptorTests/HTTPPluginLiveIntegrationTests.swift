import AutomationCore
import AutomationRuntime
import CryptoKit
import Foundation
@testable import Interceptor
@testable import Mudmouth
import MudmouthHTTPHooks
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import XCTest

/// Real loopback TCP + CONNECT + TLS on both sides of the production proxy, using the app's
/// adapter and QuickJS. The origin, trust root, activation file, consent and channels are owned
/// by each test. No capture authorization or external network service is used.
final class HTTPPluginLiveIntegrationTests: XCTestCase, @unchecked Sendable {
    var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("HTTPPluginLive-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    func testGETCredentialsReachProtectedAPIsThroughRealDirectTLSWithoutReenteringProxy() async throws {
        let secondary = LiveOutboundTransport()
        let complete = expectation(description: "both protected APIs accepted the issued credentials")
        complete.expectedFulfillmentCount = 2
        let source = """
        Interceptor.attach({response:{onLeave(res){
          Interceptor.send('bearer',{headers:{authorization:'Bearer '+res.body.accessToken}});
          Interceptor.send('cookie',{headers:{cookie:res.headers['set-cookie'].split(';')[0]}});
        }}});
        """
        let outbound: JSONValue = .object([
            "bearer": .object(["url": .string("https://api.example.com/auth/bearer"), "method": .string("GET"), "headers": .array([.string("authorization")])]),
            "cookie": .object(["url": .string("https://api.example.com/auth/cookie"), "method": .string("GET"), "headers": .array([.string("cookie")])]),
        ])
        let package = try package([
            Route(method: "GET", path: "/auth/credentials", source: source),
            Route(method: "GET", path: "/auth/bearer", source: "Interceptor.attach({response:{onLeave(){throw new Error('secondary request reentered the proxy');}}});"),
        ], readHeaders: ["set-cookie"], outbound: outbound)
        try await withNetwork(package: package, outboundTransport: secondary, outboundObserver: { binding, outcome in
            XCTAssertTrue(["bearer", "cookie"].contains(binding))
            XCTAssertEqual(outcome, .response(200))
            complete.fulfill()
        }) { network in
            secondary.use(try network.directOutboundTransport())
            let response = try await network.roundTrip(path: "/auth/credentials", body: Data(), method: .GET)
            XCTAssertEqual(response.status, 200)
            XCTAssertEqual(try Self.json(response.body), .object(["accessToken": .string("interceptor-test-token")]))
            await fulfillment(of: [complete], timeout: 5)
            let requests = network.originRequests.value
            XCTAssertEqual(requests.count, 3)
            XCTAssertTrue(requests.allSatisfy { $0.method == "GET" && $0.body.isEmpty })
            XCTAssertEqual(requests.first { $0.path == "/auth/bearer" }?.headers["authorization"], "Bearer interceptor-test-token")
            XCTAssertNil(requests.first { $0.path == "/auth/bearer" }?.headers["cookie"])
            XCTAssertEqual(requests.first { $0.path == "/auth/cookie" }?.headers["cookie"], "fixture_session=dummy-session-not-a-secret")
            XCTAssertNil(requests.first { $0.path == "/auth/cookie" }?.headers["authorization"])
            XCTAssertEqual(network.destinations.value.count, 1, "only the original CONNECT traverses the production proxy")
            XCTAssertTrue(network.processor.records.value.allSatisfy { $0.request.path == "/auth/credentials" && $0.error == nil })
            XCTAssertEqual(network.processor.records.value.filter { $0.phase == .responseLeave }.count, 1)
            let count = network.processor.records.value.count
            _ = try await network.roundTrip(path: "/auth/credentials-unmatched", body: Data(), method: .GET)
            XCTAssertEqual(network.processor.records.value.count, count, "nonmatching JSON must not invoke the credential hook")
            XCTAssertEqual(network.originRequests.value.count, 4, "nonmatching traffic must not trigger secondary requests")
        }
    }

    func testRealTLSFourPhasesUseForwardedJSONAndCONNECTAuthorityAcrossFiles() async throws {
        let routes = [
            Route(path: "/search", source: Self.fourPhaseSource),
            Route(host: "other.example.com", path: "/search", source: "Interceptor.attach({request:{onEnter(r){r.body.limit=999;}}});"),
            Route(path: "/unused", source: "throw new Error('an unselected file must never be evaluated'); Interceptor.attach({request:{onEnter(){}}});"),
        ]
        try await withNetwork(routes: routes) { network in
            let response = try await network.roundTrip(path: "/search", hostHeader: "other.example.com")
            XCTAssertEqual(try Self.json(response.body), .object([
                "maintenance": .bool(true), "originLimit": .integer(5), "requestLimit": .integer(5),
            ]))
            XCTAssertEqual(response.status, 200)
            let allPhasesFinished = await network.waitForSuccessfulPhases(4)
            XCTAssertTrue(allPhasesFinished, "all four real callbacks must finish successfully")
            let records = network.processor.records.value
            XCTAssertEqual(Set(records.filter { $0.error == nil }.map(\.phase)), Set(HTTPPluginPhase.allCases))
            XCTAssertTrue(records.allSatisfy { $0.request.host == "api.example.com" })
            XCTAssertEqual(try Self.json(XCTUnwrap(records.first { $0.phase == .requestLeave }?.request.body)), .object(["limit": .integer(5)]))
            let leave = try XCTUnwrap(records.first { $0.phase == .responseLeave })
            XCTAssertEqual(try Self.json(leave.request.body), .object(["limit": .integer(5)]))
            XCTAssertEqual(try Self.json(XCTUnwrap(leave.response?.body)), try Self.json(response.body))
            let seen = try XCTUnwrap(network.originRequests.value.first)
            XCTAssertEqual(try Self.json(seen.body), .object(["limit": .integer(5)]))
            XCTAssertEqual(seen.hostHeader, "other.example.com", "the spoofed decrypted Host is preserved as a header, not used as authority")
            XCTAssertTrue(network.destinations.value.allSatisfy { $0.host == "api.example.com" && $0.port == 443 })

            let count = network.processor.records.value.count
            let unmatched = try await network.roundTrip(path: "/missing")
            XCTAssertEqual(try Self.json(unmatched.body), .object(["maintenance": .bool(false), "originLimit": .integer(20)]))
            XCTAssertEqual(network.processor.records.value.count, count, "nonmatching traffic must not invoke or evaluate a hook file")
            XCTAssertEqual(network.originRequests.value.count, 2)
        }
    }

    func testOversizeJSONPassesThroughRealTLSInBothDirections() async throws {
        let routes = [Route(path: "/large-json", source: Self.fourPhaseSource), Route(path: "/search", source: Self.fourPhaseSource)]
        try await withNetwork(routes: routes) { network in
            var expectedBodies: [Data] = []
            for size in [24 * 1024 + 1, 64 * 1024, 1024 * 1024] {
                let prefix = "{\"limit\":20,\"label\":\"日本語😀\",\"padding\":\""
                let suffix = "\"}"
                let body = Data((prefix + String(repeating: "x", count: size - prefix.utf8.count - suffix.utf8.count) + suffix).utf8)
                XCTAssertEqual(body.count, size)
                _ = try Self.json(body)
                for chunked in [false, true] {
                    expectedBodies.append(body)
                    let response = try await network.roundTrip(path: "/large-json", body: body, chunked: chunked)
                    XCTAssertEqual(response.status, 200)
                    XCTAssertEqual(response.body, body, "the actual client must receive every original response byte")
                    XCTAssertTrue(network.processor.records.value.isEmpty, "oversized request and response must bypass all four callbacks")
                }
            }
            XCTAssertEqual(network.originRequests.value.map(\.body), expectedBodies, "the actual origin must receive every original request byte")
            let control = try await network.roundTrip(path: "/search")
            XCTAssertEqual(try Self.json(control.body), .object([
                "maintenance": .bool(true), "originLimit": .integer(5), "requestLimit": .integer(5),
            ]))
            let complete = await network.waitForSuccessfulPhases(4)
            XCTAssertTrue(complete, "the same real adapter must still invoke all callbacks for eligible traffic")
            let records = network.processor.records.value
            XCTAssertEqual(records.count, 4)
            XCTAssertTrue(records.allSatisfy { $0.error == nil && $0.request.path == "/search" })
        }
    }

    func testConcurrentTLSConnectionsKeepBothMutationsAndEveryPhaseWithoutBusy() async throws {
        try await withNetwork(routes: [Route(path: "/search", source: Self.fourPhaseSource)]) { network in
            async let first = network.roundTrip(path: "/search")
            async let second = network.roundTrip(path: "/search")
            let responses = try await [first, second]
            for response in responses {
                XCTAssertEqual(try Self.json(response.body), .object([
                    "maintenance": .bool(true), "originLimit": .integer(5), "requestLimit": .integer(5),
                ]))
            }
            let complete = await network.waitForSuccessfulPhases(8)
            XCTAssertTrue(complete, "ordinary overlap on one live adapter must preserve all callbacks")
            let records = network.processor.records.value
            XCTAssertFalse(records.contains { $0.error == .busy }, "the live adapter must queue ordinary overlap before VM admission")
            XCTAssertTrue(records.allSatisfy { $0.error == nil })
            let connections = Dictionary(grouping: records, by: { $0.request.id })
            XCTAssertEqual(connections.count, 2)
            for phases in connections.values {
                XCTAssertEqual(phases.count, 4)
                XCTAssertEqual(Set(phases.map(\.phase)), Set(HTTPPluginPhase.allCases))
            }
            XCTAssertEqual(network.originRequests.value.count, 2)
            for request in network.originRequests.value {
                XCTAssertEqual(try Self.json(request.body), .object(["limit": .integer(5)]))
            }
        }
    }

    func testProductionCONNECTForwards100And103BeforeNextEligibleExchange() async throws {
        try await withNetwork(routes: [Route(path: "/search", source: Self.fourPhaseSource)]) { network in
            let responses = try await network.expectContinueThenEligible(path: "/search")
            XCTAssertEqual(responses[0].informationalStatuses, [100, 103])
            XCTAssertEqual(responses[0].status, 200)
            XCTAssertEqual(try Self.json(responses[0].body), .object([
                "maintenance": .bool(false), "originLimit": .integer(20),
            ]), "Expect traffic streams unchanged while its client waits for the actual 100 response")
            XCTAssertTrue(responses[1].informationalStatuses.isEmpty)
            XCTAssertEqual(responses[1].status, 200)
            XCTAssertEqual(try Self.json(responses[1].body), .object([
                "maintenance": .bool(true), "originLimit": .integer(5), "requestLimit": .integer(5),
            ]), "the next exchange on the same CONNECT channel must retain its FIFO association")
            let complete = await network.waitForSuccessfulPhases(4)
            XCTAssertTrue(complete)
            let records = network.processor.records.value
            XCTAssertEqual(records.count, 4, "Expect bypass must not invoke hooks or consume the next exchange")
            XCTAssertTrue(records.allSatisfy { $0.error == nil })
            XCTAssertEqual(Set(records.map(\.phase)), Set(HTTPPluginPhase.allCases))
            XCTAssertEqual(network.originRequests.value.count, 2)
            XCTAssertEqual(try network.originRequests.value.map { try Self.json($0.body) }, [
                .object(["limit": .integer(20)]), .object(["limit": .integer(5)]),
            ])
            XCTAssertEqual(network.originConnections.value.count, 1, "both HTTP exchanges share one real upstream TLS connection")
        }
    }

    func testSDKEmittedFilesystemPackageRunsThroughRealTLSAdapter() async throws {
        let bytes = try XCTUnwrap(SDKFilesystemHookFixture.package)
        XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), SDKFilesystemHookFixture.sha256)
        let package = try PluginPackage.validate(bytes)
        XCTAssertEqual(package.manifest.schemaVersion, 2)
        XCTAssertEqual(package.sourceFiles.count, 2)
        try await withNetwork(package: package) { network in
            let response = try await network.roundTrip(path: "/search")
            XCTAssertEqual(try Self.json(response.body), .object([
                "maintenance": .bool(true), "originLimit": .integer(5), "requestLimit": .integer(5),
            ]))
            let complete = await network.waitForSuccessfulPhases(4)
            XCTAssertTrue(complete)
            let records = network.processor.records.value
            XCTAssertEqual(records.count, 4)
            XCTAssertTrue(records.allSatisfy { $0.error == nil })
            XCTAssertEqual(Set(records.map(\.phase)), Set(HTTPPluginPhase.allCases))
            XCTAssertEqual(try Self.json(XCTUnwrap(network.originRequests.value.first?.body)), .object(["limit": .integer(5)]))
        }
    }

    func testScriptErrorAndInfiniteLoopFallBackThenRealAdapterRecovers() async throws {
        let routes = [
            Route(path: "/error", source: "Interceptor.attach({request:{onEnter(){throw new Error('expected script failure');}}});"),
            Route(path: "/timeout", source: "Interceptor.attach({request:{onEnter(){while(true){}}}});"),
            Route(path: "/search", source: Self.fourPhaseSource),
        ]
        try await withNetwork(routes: routes) { network in
            for path in ["/error", "/timeout"] {
                let response = try await network.roundTrip(path: path)
                XCTAssertEqual(try Self.json(response.body), .object(["maintenance": .bool(false), "originLimit": .integer(20)]), path)
            }
            let recovered = try await network.roundTrip(path: "/search")
            XCTAssertEqual(try Self.json(recovered.body), .object([
                "maintenance": .bool(true), "originLimit": .integer(5), "requestLimit": .integer(5),
            ]))
            let errors = network.processor.records.value.compactMap(\.error)
            XCTAssertTrue(errors.contains(.scriptError))
            XCTAssertTrue(errors.contains(.timeout), "the infinite VM must hit the actual native deadline")
            XCTAssertEqual(network.originRequests.value.count, 3, "fallback and recovery both reach the real TLS origin")
        }
    }

    func testRevokedGrantOrConsentAfterEvaluationClosesBeforeForwarding() async throws {
        for revokeActivation in [true, false] {
            try await withNetwork(routes: [Route(path: "/search", source: Self.fourPhaseSource)], afterSuccess: { store, consent, phase in
                guard phase == .requestEnter else { return }
                if revokeActivation {
                    _ = try await store.revokeAll()
                } else {
                    consent.value = false
                }
            }) { network in
                do {
                    _ = try await network.roundTrip(path: "/search")
                    XCTFail("revocation must close instead of returning a response")
                } catch {
                    XCTAssertNotEqual(error as? WireFailure, .timeout, "revocation must close promptly, not merely exhaust the test deadline")
                    XCTAssertEqual(network.originRequests.value.count, 0, "no request body may reach the origin after revocation")
                    XCTAssertEqual(network.processor.records.value.filter { $0.phase == .requestEnter && $0.error == nil }.count, 1,
                                   "revocation is injected only after the real VM successfully evaluated the enter hook")
                    let authorized = await network.processor.isAuthorized()
                    XCTAssertFalse(authorized)
                }
            }
        }
    }

    func testBytesFollowingCONNECTInTheSameWriteCloseWithoutHTTPForwarding() async throws {
        try await withNetwork(routes: [Route(path: "/search", source: Self.fourPhaseSource)]) { network in
            let client = try await network.rawClient()
            let reader = ConnectReply(loop: client.eventLoop)
            try await client.pipeline.addHandler(reader).get()
            var bytes = client.allocator.buffer(capacity: 128)
            bytes.writeString("CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443\r\n\r\n")
            // A partial ClientHello arrives before CONNECT is established. It must never be
            // interpreted as HTTPServerRequestPart or forwarded into the upstream TLS channel.
            bytes.writeBytes([0x16, 0x03, 0x01, 0x00, 0x01, 0x00])
            try? await client.writeAndFlush(bytes).get()
            do {
                try await self.waitForCONNECTReply(reader, client: client)
                XCTFail("early CONNECT bytes must close the connection")
            } catch {
                if error as? WireFailure == .invalidCONNECT {
                    XCTAssertTrue(reader.statusCode.map { (400 ..< 600).contains($0) } == true,
                                  "an HTTP rejection must be explicit, rather than a malformed success reply")
                } else {
                    XCTAssertEqual(error as? WireFailure, .closed, "early bytes must be rejected promptly")
                }
                let closed = self.expectation(description: "rejected CONNECT peer closed promptly")
                client.closeFuture.whenComplete { _ in closed.fulfill() }
                let completed = await XCTWaiter.fulfillment(of: [closed], timeout: 2)
                XCTAssertEqual(completed, .completed, "an HTTP rejection must also close the peer")
                XCTAssertFalse(reader.didReceiveOK)
                XCTAssertEqual(network.originRequests.value.count, 0)
                XCTAssertTrue(network.processor.records.value.isEmpty)
            }
        }
    }

    func testRejectedCONNECTReplyCancelsClientDeadlineWithoutClosingOpenPeer() async throws {
        try await withNetwork(routes: [Route(path: "/search", source: Self.fourPhaseSource)]) { network in
            let client = try await network.delayedRejectionClient()
            let reader = ConnectReply(loop: client.eventLoop)
            try await client.pipeline.addHandler(reader).get()
            var request = client.allocator.buffer(capacity: 128)
            request.writeString("CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443\r\n\r\n")
            try await client.writeAndFlush(request).get()
            do {
                try await self.waitForCONNECTReply(reader, client: client, timeout: .seconds(1))
                XCTFail("the test peer must return an explicit rejection")
            } catch {
                XCTAssertEqual(error as? WireFailure, .invalidCONNECT)
                XCTAssertEqual(reader.statusCode, 403)
            }
            let observing = LiveLocked(true)
            let unexpectedClose = self.expectation(description: "reply deadline must not close an open peer after403")
            unexpectedClose.isInverted = true
            client.closeFuture.whenComplete { _ in
                if observing.value {
                    unexpectedClose.fulfill()
                }
            }
            let observed = await XCTWaiter.fulfillment(of: [unexpectedClose], timeout: 1.25)
            observing.value = false
            XCTAssertEqual(observed, .completed)
            XCTAssertTrue(client.isActive, "a test timer must not masquerade as the peer's TCP close")
        }
    }

    func testProxyCanStopAndRestartWithoutLeavingItsOldListenerOpen() async throws {
        try await withNetwork(routes: [Route(path: "/search", source: Self.fourPhaseSource)]) { network in
            for iteration in 0 ..< 2 {
                let response = try await network.roundTrip(path: "/search")
                XCTAssertEqual(try Self.json(response.body).objectValue?["requestLimit"], .integer(5))
                let complete = await network.waitForSuccessfulPhases(4)
                XCTAssertTrue(complete)
                if iteration == 0 {
                    try await network.restartProxy()
                    network.processor.records.value = []
                }
            }
            XCTAssertEqual(network.originRequests.value.count, 2)
        }
    }
}
