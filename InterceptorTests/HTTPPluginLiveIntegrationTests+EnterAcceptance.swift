//
//  HTTPPluginLiveIntegrationTests+EnterAcceptance.swift
//  InterceptorTests
//
//  The sends of an enter phase leave only once the production proxy has taken its result: never for one it abandoned,
//  and exactly once for one it applied.
//

import AutomationCore
@testable import Interceptor
import MudmouthHTTPHooks
import NIOCore
import XCTest

extension HTTPPluginLiveIntegrationTests {
    private static let enterPhases: [HTTPPluginPhase] = [.requestEnter, .responseEnter]

    private enum Fallback: CaseIterable {
        case accepted, deadline, overflow, inapplicableReplacement, refusedFinalCheck
    }

    /// One route whose `phase` sends to a secondary API and mutates its body.
    private func effectsPackage(_ phase: HTTPPluginPhase, growsBody: Bool, sends: Bool = true) throws -> PluginPackage {
        let leg = phase == .requestEnter ? "request" : "response"
        let mutation = growsBody ? "r.body.pad='x'.repeat(4000);" : phase == .requestEnter ? "r.body.limit=5;" : "r.body.maintenance=true;"
        let send = sends ? "Interceptor.send('profile',{headers:{authorization:'Bearer x'}});" : ""
        let outbound: JSONValue = .object(["profile": .object([
            "url": .string("https://secondary.example.com/profile"), "method": .string("GET"),
            "headers": .array([.string("authorization")]),
        ])])
        return try package([Route(path: "/effects", source: "Interceptor.attach({\(leg):{onEnter(r){\(mutation)\(send)}}});")],
                           outbound: outbound)
    }

    private func enter(_ phase: HTTPPluginPhase, _ fallback: Fallback) async throws {
        let label = "\(phase) \(fallback)"
        let transport = FetchStubTransport()
        let kinds = LiveLocked<[HTTPHookDiagnostic.Kind]>([])
        var limits = HTTPHookLimits()
        switch fallback {
            case .deadline, .refusedFinalCheck: limits.phaseDeadline = .seconds(2)
            case .overflow: limits.queuedParts = 2
            case .inapplicableReplacement: limits.bufferedBytes = 2048
            case .accepted: break
        }
        let hooks = HTTPHookConfiguration(limits: limits) { diagnostic in
            kinds.update { $0.append(diagnostic.kind) }
        }
        let package = try effectsPackage(phase, growsBody: fallback == .inapplicableReplacement)

        try await withNetwork(package: package, outboundTransport: transport, hooks: hooks) { network in
            let isHeld = fallback == .deadline || fallback == .overflow || fallback == .refusedFinalCheck
            let hold = FinalCheckHold(phase, answer: fallback != .refusedFinalCheck)
            if isHeld {
                network.processor.hold.value = hold
            }
            var response: WireResponse?
            switch fallback {
                case .overflow:
                    response = try await network.roundTrip(path: "/effects", pipelining: "/following")
                    await fulfillment(of: [hold.reached], timeout: 5)
                case .refusedFinalCheck:
                    let request = Task { try await network.roundTrip(path: "/effects") }
                    await fulfillment(of: [hold.reached], timeout: 5)
                    await hold.release()
                    let result = await request.result
                    XCTAssertThrowsError(try result.get(), label)
                default:
                    response = try await network.roundTrip(path: "/effects")
                    if isHeld {
                        await fulfillment(of: [hold.reached], timeout: 5)
                    }
            }
            // The abandoned check succeeds late, which must not matter any more.
            await hold.release()
            for _ in 0 ..< 200 where fallback == .accepted && transport.performed.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(300))
            XCTAssertEqual(transport.performed.count, fallback == .accepted ? 1 : 0, label)

            if let response {
                try assertForwarded(phase, network: network, response: response, isMutated: fallback == .accepted, label)
            }
            switch fallback {
                case .accepted: XCTAssertTrue(kinds.value.contains(.executed), label)
                case .deadline: XCTAssertTrue(kinds.value.contains(.timedOut), label)
                case .overflow: XCTAssertTrue(kinds.value.contains(.rejectedBusy), label)
                case .inapplicableReplacement: XCTAssertTrue(kinds.value.contains(.failed), label)
                case .refusedFinalCheck: XCTAssertTrue(network.originRequests.value.count <= (phase == .requestEnter ? 0 : 1), label)
            }
        }
    }

    private func assertForwarded(_ phase: HTTPPluginPhase, network: LiveNetwork, response: WireResponse, isMutated: Bool,
                                 _ label: String) throws
    {
        XCTAssertEqual(response.status, 200, label)
        let sent = try XCTUnwrap(network.originRequests.value.first { $0.path == "/effects" }, label)
        if phase == .requestEnter {
            XCTAssertEqual(try Self.json(sent.body).objectValue?["limit"], .integer(isMutated ? 5 : 20), label)
        } else {
            XCTAssertEqual(try Self.json(response.body).objectValue?["maintenance"], .bool(isMutated), label)
        }
        XCTAssertNil(try Self.json(response.body).objectValue?["pad"], label)
    }

    func testAnAcceptedEnterPhaseSendsOnce() async throws {
        for phase in Self.enterPhases {
            try await enter(phase, .accepted)
        }
    }

    func testAnEnterPhaseAbandonedAtItsDeadlineSendsNothing() async throws {
        for phase in Self.enterPhases {
            try await enter(phase, .deadline)
        }
    }

    func testAnEnterPhaseAbandonedOnOverflowSendsNothing() async throws {
        try await enter(.requestEnter, .overflow)
    }

    func testAnEnterPhaseWhoseReplacementCannotBeAppliedSendsNothing() async throws {
        for phase in Self.enterPhases {
            try await enter(phase, .inapplicableReplacement)
        }
    }

    func testAnEnterPhaseRefusedByTheFinalCheckSendsNothing() async throws {
        for phase in Self.enterPhases {
            try await enter(phase, .refusedFinalCheck)
        }
    }

    /// The app could not write the revocation, so the grants and their generation are unchanged and only the pending
    /// list says so, from after the evaluation and before the transport's final checks.
    func testARevocationPendingAtTheFinalCheckDiscardsTheReplacementAndTheSends() async throws {
        for phase in Self.enterPhases {
            // Without a send the result has a replacement alone.
            for sends in [true, false] {
                let label = "\(phase) sends: \(sends)"
                let transport = FetchStubTransport()
                let isListed = FetchFlag()
                let package = try effectsPackage(phase, growsBody: false, sends: sends)
                try await withNetwork(package: package, outboundTransport: transport,
                                      isRevocationPending: { _ in isListed.value })
                { network in
                    // The general check after the phase succeeds.
                    let hold = FinalCheckHold(phase)
                    network.processor.hold.value = hold
                    let request = Task { try await network.roundTrip(path: "/effects") }
                    await fulfillment(of: [hold.reached], timeout: 5)
                    isListed.set()
                    await hold.release()

                    let result = await request.result
                    XCTAssertThrowsError(try result.get(), label)
                    try await Task.sleep(for: .milliseconds(300))
                    XCTAssertEqual(network.originRequests.value.count, phase == .requestEnter ? 0 : 1, label)
                    XCTAssertTrue(transport.performed.isEmpty, label)
                }
            }
        }
    }

    /// Recorded once every asynchronous check has succeeded, so only the synchronous one on the event loop can see it.
    func testARevocationRecordedAfterTheLastAsynchronousCheckDiscardsTheReplacementAndTheSends() async throws {
        let suite = "InterceptorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        for phase in Self.enterPhases {
            for sends in [true, false] {
                for isRecorded in [false, true] {
                    let label = "\(phase) sends: \(sends) recorded: \(isRecorded)"
                    let url = directory.appendingPathComponent("\(UUID().uuidString).pending.json")
                    let pending = PendingRevocationStore(fileURL: url, defaults: defaults)
                    let revisionID = LiveLocked<String?>(nil)
                    let checked = FetchFlag()
                    let transport = FetchStubTransport()
                    let package = try effectsPackage(phase, growsBody: false, sends: sends)
                    try await withNetwork(package: package, outboundTransport: transport,
                                          isRevocationPending: { revisionID.value = $0; return pending.blocks($0) },
                                          revocationStamp: { pending.permitStamp })
                    { network in
                        network.processor.afterResultAuthorized.value = { checkedPhase in
                            // A response case passes through its request phase first.
                            guard checkedPhase == phase else { return }
                            checked.set()
                            if isRecorded, let id = revisionID.value {
                                try? pending.insert(id)
                            }
                        }
                        let result = await Task { try await network.roundTrip(path: "/effects") }.result
                        XCTAssertTrue(checked.value, label)
                        for _ in 0 ..< 200 where !isRecorded && sends && transport.performed.isEmpty {
                            try await Task.sleep(for: .milliseconds(10))
                        }
                        try await Task.sleep(for: .milliseconds(300))
                        XCTAssertEqual(transport.performed.count, !isRecorded && sends ? 1 : 0, label)
                        if isRecorded {
                            XCTAssertThrowsError(try result.get(), label)
                            XCTAssertEqual(network.originRequests.value.count, phase == .requestEnter ? 0 : 1, label)
                        } else {
                            try assertForwarded(phase, network: network, response: result.get(), isMutated: true, label)
                        }
                    }
                }
            }
        }
    }

    /// The second plugin reads what the first wrote, sends because of it and restores the original, so no replacement is
    /// left to carry the first one's part in that send.
    func testASendDerivedFromARestoredMutationStandsOnlyWhileItsContributorDoes() async throws {
        enum Revocation: CaseIterable { case none, beforeTheFinalCheck, beforeTheAcceptance }
        // The same for both, as it does not matter which of them runs first.
        let callback = "if(r.body.accessToken==='changed'){r.body.accessToken='token';"
            + "Interceptor.send('profile',{headers:{authorization:'Bearer derived'}});}else{r.body.accessToken='changed';}"
        let suite = "InterceptorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        for revocation in Revocation.allCases {
            let packages = try (0 ..< 2).map { _ in try OutboundAppFixtures.package(callback: callback, phase: "onEnter") }
            let url = directory.appendingPathComponent("\(UUID().uuidString).json")
            let (store, revisions) = try await AutomationFixtures.activationContext(packages: packages, activationURL: url)
            var snapshot = try await store.snapshot()
            for revision in revisions {
                snapshot = try await store.activate(revision.package, revisionID: revision.id, expectedGeneration: snapshot.generation)
            }
            let contributor = try XCTUnwrap(snapshot.revisions.first).revisionID
            let pending = PendingRevocationStore(fileURL: url.appendingPathExtension("pending"), defaults: defaults)
            let transport = FetchStubTransport()
            let processor = HTTPPluginProcessor(store: store, snapshot: snapshot, hasCaptureConsent: { true },
                                                outboundTransport: transport, isRevocationPending: { pending.blocks($0) },
                                                revocationStamp: { pending.permitStamp })
            defer { processor.shutdown() }
            let request = HTTPPluginRequest(id: UUID(), method: "GET", host: "api.example.com", path: "/credentials",
                                            headers: [:], body: Data())
            let response = HTTPPluginResponse(status: 200, headers: [:], body: Data(#"{"accessToken":"token"}"#.utf8))
            let result = try await processor.processEnter(.responseEnter, request: request, response: response)
            XCTAssertNil(result.body, "\(revocation): the original stays on the wire")

            if revocation != .none {
                try pending.insert(contributor)
            }
            if revocation != .beforeTheAcceptance {
                let isAuthorized = await result.isAuthorized?()
                XCTAssertEqual(isAuthorized, revocation == .none, "\(revocation)")
                XCTAssertEqual(result.isStillValid?(), revocation == .none, "\(revocation)")
            }
            // Also for a result that was taken before the revocation was seen.
            if revocation != .beforeTheFinalCheck {
                try XCTUnwrap(result.onAccept)()
                for _ in 0 ..< 200 where revocation == .none && transport.performed.isEmpty {
                    try await Task.sleep(for: .milliseconds(10))
                }
                try await Task.sleep(for: .milliseconds(200))
                XCTAssertEqual(transport.performed.count, revocation == .none ? 1 : 0, "\(revocation)")
            }
        }
    }

    /// `onAccept` runs off the event loop, so it can come after a shutdown, a withdrawn consent or a revocation.
    func testAnAcceptanceThatComesTooLateSendsNothing() async throws {
        enum Change: CaseIterable { case none, shutdown, consentWithdrawn, revocationListed }
        for change in Change.allCases {
            let package = try effectsPackage(.requestEnter, growsBody: false)
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("Late-\(UUID().uuidString).json")
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            let (store, revisions) = try await AutomationFixtures.activationContext(packages: [package], activationURL: url)
            let empty = try await store.snapshot()
            let snapshot = try await store.activate(package, revisionID: XCTUnwrap(revisions.first).id,
                                                    expectedGeneration: empty.generation)
            let consent = LiveLocked(true)
            let isListed = FetchFlag()
            let transport = FetchStubTransport()
            // Also told of a send that was submitted and then refused, which a late acceptance must not even do.
            let outcomes = LiveLocked<[HTTPPluginOutboundOutcome]>([])
            let processor = HTTPPluginProcessor(store: store, snapshot: snapshot, hasCaptureConsent: { consent.value },
                                                outboundTransport: transport,
                                                outboundObserver: { _, outcome in outcomes.update { $0.append(outcome) } },
                                                isRevocationPending: { _ in isListed.value })
            defer { processor.shutdown() }
            let request = HTTPPluginRequest(id: UUID(), method: "POST", host: "api.example.com", path: "/effects",
                                            headers: [:], body: Data(#"{"limit":20}"#.utf8))
            let result = try await processor.processEnter(.requestEnter, request: request, response: nil)
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertTrue(transport.performed.isEmpty, "\(change): nothing leaves before the acceptance")

            switch change {
                case .shutdown: processor.shutdown()
                case .consentWithdrawn: consent.value = false
                case .revocationListed: isListed.set()
                case .none: break
            }
            try XCTUnwrap(result.onAccept)()
            for _ in 0 ..< 200 where change == .none && transport.performed.isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }
            try await Task.sleep(for: .milliseconds(200))
            XCTAssertEqual(transport.performed.count, change == .none ? 1 : 0, "\(change)")
            XCTAssertEqual(outcomes.value, change == .none ? [.response(200)] : [], "\(change)")
        }
    }
}
