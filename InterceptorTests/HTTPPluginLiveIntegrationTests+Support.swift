//
//  HTTPPluginLiveIntegrationTests+Support.swift
//  InterceptorTests
//
//  The fixtures that build a plugin package and a live proxy around it, and the tests of that proxy's lifetime.
//

import AutomationCore
import Foundation
@testable import Interceptor
@testable import Mudmouth
import MudmouthHTTPHooks
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import XCTest

extension HTTPPluginLiveIntegrationTests {
    func testProxyStopIsBoundedWhenCONNECTClientWithholdsTLSHandshakeAndReads() async throws {
        try await withNetwork(routes: [Route(path: "/search", source: Self.fourPhaseSource)]) { network in
            let client = try await network.connectWithoutTLS()
            let accepted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                !network.originConnections.value.isEmpty
            }, object: nil)
            let originAccepted = await XCTWaiter.fulfillment(of: [accepted], timeout: 2)
            XCTAssertEqual(originAccepted, .completed)
            let originPeers = network.originConnections.value
            let stopped = self.expectation(description: "proxy stop finished within TLS shutdown allowance")
            let joined = self.expectation(description: "owned stop task joined")
            let stopping = Task {
                await network.stopProxy()
                stopped.fulfill()
                joined.fulfill()
            }
            defer { stopping.cancel(); client.close(promise: nil) }
            let completed = await XCTWaiter.fulfillment(of: [stopped], timeout: 8)
            XCTAssertEqual(completed, .completed, "NIOSSL's configured five-second shutdown must remain bounded for a silent peer")
            XCTAssertFalse(network.listenerIsActive)
            if completed != .completed {
                client.close(promise: nil)
            }
            // Resume reads only after measuring stop, to observe the remote TCP close.
            try? await client.setOption(ChannelOptions.autoRead, value: true).get()
            let released = self.expectation(description: "client and paired origin connections closed")
            released.expectedFulfillmentCount = originPeers.count + 1
            for channel in originPeers + [client] {
                channel.closeFuture.whenComplete { _ in released.fulfill() }
            }
            let channelsClosed = await XCTWaiter.fulfillment(of: [released], timeout: 2)
            XCTAssertEqual(channelsClosed, .completed)
            let stopJoined = await XCTWaiter.fulfillment(of: [joined], timeout: 2)
            XCTAssertEqual(stopJoined, .completed)
            if stopJoined == .completed {
                await stopping.value
            }
            XCTAssertTrue(network.processor.records.value.isEmpty)
            XCTAssertTrue(network.originRequests.value.isEmpty)
        }
    }

    func testDuplicateProxyStartRejectsWithoutReplacingActiveListenerOrProcessor() async throws {
        try await withNetwork(routes: [Route(path: "/search", source: Self.fourPhaseSource)]) { network in
            do {
                let unexpected = try await network.duplicateStartWithoutProcessor()
                try? await unexpected.close().get()
                XCTFail("an active proxy deliberately rejects a second start")
            } catch LocalProxyChannels.Failure.alreadyRunning {
                XCTAssertTrue(network.listenerIsActive)
            }
            let response = try await network.roundTrip(path: "/search")
            XCTAssertEqual(try Self.json(response.body), .object([
                "maintenance": .bool(true), "originLimit": .integer(5), "requestLimit": .integer(5),
            ]))
            let complete = await network.waitForSuccessfulPhases(4)
            XCTAssertTrue(complete, "the originally active processor must still run all four callbacks")
            XCTAssertTrue(network.processor.records.value.allSatisfy { $0.error == nil })
        }
    }
}

extension HTTPPluginLiveIntegrationTests {
    func waitForCONNECTReply(_ reader: ConnectReply, client: Channel, timeout: TimeAmount = .seconds(5)) async throws {
        let deadline = client.eventLoop.scheduleTask(in: timeout) {
            reader.fail(WireFailure.timeout)
            client.close(promise: nil)
        }
        // Cancel on the event loop even if the awaiting task resumes late.
        reader.result.whenComplete { _ in deadline.cancel() }
        // This scope ends at the HTTP reply, before any independent peer-close observation.
        defer { deadline.cancel() }
        try await reader.result.get()
    }

    struct Route {
        var host = "api.example.com"
        var method = "POST"
        let path: String
        let source: String
        var file: String {
            "hooks/\(host)\(path)/\(method).js"
        }
    }

    func package(_ routes: [Route], readHeaders: [String] = [], outbound: JSONValue? = nil) throws -> PluginPackage {
        let matches: [JSONValue] = routes.map { route in
            var hooks: [String: JSONValue] = [:]
            for leg in ["request", "response"] {
                var phases: [String: JSONValue] = [:]
                for phase in ["onEnter", "onLeave"] where route.source.contains(phase + "(") {
                    // The fixture below has callbacks for both legs. Failure-only fixtures have
                    // request callbacks; explicit per-leg presence keeps their manifest exact.
                    if route.source.contains(leg + ":{") {
                        phases[phase] = .string(route.file)
                    }
                }
                if !phases.isEmpty {
                    hooks[leg] = .object(phases)
                }
            }
            return .object([
                "hosts": .array([.string(route.host)]), "methods": .array([.string(route.method)]),
                "path": .object(["kind": .string("exact"), "value": .string(route.path)]), "hooks": .object(hooks),
            ])
        }
        var fields: [String: JSONValue] = [
            "schemaVersion": .integer(2), "id": .string(UUID().uuidString), "name": .string("Live TLS fixture"), "version": .string("1.0.0"),
            "matches": .array(matches),
            "read": .object(["metadata": .array(["method", "host", "path", "status"].map(JSONValue.string)),
                             "headers": .array(readHeaders.map(JSONValue.string)), "queryKeys": .array([]), "body": .object(["mode": .string("json")])]),
            "write": .object(["requestBody": .bool(true), "responseBody": .bool(true)]),
            "endpointBindings": .array([]), "settings": .object([:]),
        ]
        if let outbound { fields["outbound"] = outbound }
        let manifest = JSONValue.object(fields)
        let files = Dictionary(uniqueKeysWithValues: routes.map { ($0.file, JSONValue.string($0.source)) })
        return try PluginPackage.validate(JSONValue.object(["manifest": manifest, "sourceFiles": .object(files)]).data())
    }

    func withNetwork(
        routes: [Route],
        afterSuccess: (@Sendable (PluginActivationStore, LiveLocked<Bool>, HTTPPluginPhase) async throws -> Void)? = nil,
        body: (LiveNetwork) async throws -> Void,
    ) async throws {
        let package = try package(routes)
        try await withNetwork(package: package, afterSuccess: afterSuccess, body: body)
    }

    func withNetwork(
        package: PluginPackage,
        afterSuccess: (@Sendable (PluginActivationStore, LiveLocked<Bool>, HTTPPluginPhase) async throws -> Void)? = nil,
        outboundTransport: (any HTTPPluginOutboundTransport)? = nil,
        outboundObserver: (@Sendable (String, HTTPPluginOutboundOutcome) -> Void)? = nil,
        hooks: HTTPHookConfiguration = .init(),
        isRevocationPending: @escaping @Sendable (String) -> Bool = { _ in false },
        revocationStamp: @escaping @Sendable () -> String? = { "" },
        body: (LiveNetwork) async throws -> Void,
    ) async throws {
        let (store, revisions) = try await AutomationFixtures.activationContext(packages: [package], activationURL: directory.appendingPathComponent(UUID().uuidString + ".json"))
        let empty = try await store.snapshot()
        let snapshot = try await store.activate(package, revisionID: XCTUnwrap(revisions.first).id, expectedGeneration: empty.generation)
        let consent = LiveLocked(true)
        let adapter = HTTPPluginProcessor(store: store, snapshot: snapshot, hasCaptureConsent: { consent.value },
                                          outboundTransport: outboundTransport ?? HTTPPluginDirectTransport(), outboundObserver: outboundObserver,
                                          isRevocationPending: isRevocationPending, revocationStamp: revocationStamp)
        let processor = WitnessingProcessor(delegate: adapter, afterSuccess: { phase in try await afterSuccess?(store, consent, phase) })
        let network = LiveNetwork(processor: processor, consent: consent)
        network.hooks = hooks
        do {
            try await network.start()
            try await body(network)
            adapter.shutdown()
            await network.stop()
        } catch {
            adapter.shutdown()
            await network.stop()
            throw error
        }
    }

    static func json(_ bytes: Data) throws -> JSONValue {
        try JSONValue(parsing: bytes)
    }

    static let fourPhaseSource = """
    Interceptor.attach({request:{
      onEnter(r){if(r.host!=='api.example.com')throw new Error('wrong authority');r.body.limit=5;},
      onLeave(r){
        if(r.body.limit!==5)throw new Error('request leave needs forwarded body');
        const rejected=(()=>{try{r.body.limit=99;return false;}catch{return true;}})();
        if(!rejected||r.body.limit!==5)throw new Error('request leave must be read-only');
      }
    },response:{
      onEnter(r){
        if(!r.request.body||r.request.body.limit!==5)throw new Error('forwarded request missing');
        const rejected=(()=>{try{r.request.body.limit=99;return false;}catch{return true;}})();
        if(!rejected||r.request.body.limit!==5)throw new Error('associated request must be read-only');
        r.body.maintenance=true;r.body.requestLimit=r.request.body.limit;
      },
      onLeave(r){
        if(r.body.maintenance!==true||r.body.requestLimit!==5||r.request.body.limit!==5)throw new Error('response leave needs both forwarded bodies');
        const rejected=(()=>{try{r.body.maintenance=false;return false;}catch{return true;}})();
        const requestRejected=(()=>{try{r.request.body.limit=99;return false;}catch{return true;}})();
        if(!rejected||!requestRejected)throw new Error('response leave must be read-only');
      }
    }});
    """
}
