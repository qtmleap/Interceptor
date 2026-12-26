//
//  HTTPPluginMixedExecutionTests.swift
//  InterceptorTests
//
//  One response matched by several plugins: the sends of one never wait on, or get lost with, the fetch run of another.
//

import AutomationCore
@testable import Interceptor
import MudmouthHTTPHooks
import os
import XCTest

final class HTTPPluginMixedExecutionTests: XCTestCase, @unchecked Sendable {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL.temporaryDirectory.appending(path: "MixedExecution-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: directory)
    }

    private struct Harness {
        let processor: HTTPPluginProcessor
        let store: PluginActivationStore
        let completions: FetchCompletions
    }

    private static func send(_ token: String) -> String {
        "Interceptor.send('profile',{headers:{authorization:'Bearer \(token)'}});"
    }

    /// Fetches `path` of the declared origin, and then runs `then`.
    private static func fetch(_ path: String, then: String = "") -> String {
        "return (async()=>{await fetch('https://secondary.example.com/\(path)');\(then)})();"
    }

    private func harness(_ callbacks: [String], transport: FetchStubTransport,
                         hasCaptureConsent: @escaping @Sendable () -> Bool = { true }) async throws -> Harness
    {
        let packages = try callbacks.map { try OutboundAppFixtures.package(callback: $0) }
        let (store, revisions) = try await AutomationFixtures.activationContext(packages: packages,
                                                                                activationURL: directory.appending(path: "active.json"))
        var snapshot = try await store.snapshot()
        for revision in revisions {
            snapshot = try await store.activate(revision.package, revisionID: revision.id, expectedGeneration: snapshot.generation)
        }
        let completions = FetchCompletions()
        let processor = HTTPPluginProcessor(store: store, snapshot: snapshot, hasCaptureConsent: hasCaptureConsent,
                                            outboundTransport: transport, fetchObserver: { completions.append($0) })
        return Harness(processor: processor, store: store, completions: completions)
    }

    private func leave(_ harness: Harness) async throws {
        let request = HTTPPluginRequest(id: UUID(), method: "GET", host: "api.example.com", path: "/credentials",
                                        headers: [:], body: Data())
        let response = HTTPPluginResponse(status: 200, headers: [:], body: Data(#"{"accessToken":"token"}"#.utf8))
        _ = try await harness.processor.process(.responseLeave, request: request, response: response)
    }

    private func waitUntil(_ condition: () -> Bool) async {
        for _ in 0 ..< 500 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func sent(_ transport: FetchStubTransport) -> [String] {
        transport.performed.compactMap { $0.headers["authorization"] }.sorted()
    }

    func testASendIsDeliveredWhenAnotherPluginsFetchFails() async throws {
        let transport = FetchStubTransport { _ in .failed }
        let harness = try await harness([Self.send("a"), Self.fetch("profile", then: Self.send("b"))], transport: transport)
        defer { harness.processor.shutdown() }

        try await leave(harness)
        await waitUntil { !harness.completions.values.isEmpty && !transport.performed.isEmpty }
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(harness.completions.values, [.failed])
        XCTAssertEqual(sent(transport), ["Bearer a"])
    }

    func testASendIsDeliveredWhileTheFetchSlotIsBusy() async throws {
        let gate = FetchGate()
        let transport = FetchStubTransport { _ in await gate.wait(); return .response(status: 200, body: Data()) }
        let harness = try await harness([Self.send("a"), Self.fetch("profile")], transport: transport)
        defer { harness.processor.shutdown() }

        try await leave(harness)
        await transport.waitUntilEntered(1)
        try await leave(harness)
        // Both while the only fetch run is still blocked.
        await waitUntil { transport.performed.count == 2 }

        XCTAssertEqual(sent(transport), ["Bearer a", "Bearer a"])
        XCTAssertEqual(harness.completions.values, [.rejected])
        await gate.open()
        await waitUntil { harness.completions.values.count == 2 }
        XCTAssertEqual(harness.completions.values.last, .completed)
    }

    /// Whichever of the two runs first, the failure of one neither skips the other nor drops its send.
    func testAFailedRunDoesNotKeepTheOtherRunFromRunningAndSending() async throws {
        let transport = FetchStubTransport { $0.path == "/fail" ? .failed : .response(status: 200, body: Data()) }
        let harness = try await harness([
            Self.fetch("fail", then: Self.send("failed")), Self.fetch("ok", then: Self.send("ok")),
        ], transport: transport)
        defer { harness.processor.shutdown() }

        try await leave(harness)
        await waitUntil { !harness.completions.values.isEmpty && !transport.performed.isEmpty }
        try await Task.sleep(for: .milliseconds(200))

        XCTAssertEqual(harness.completions.values, [.failed])
        XCTAssertEqual(transport.fetched.map(\.path).sorted(), ["/fail", "/ok"])
        XCTAssertEqual(sent(transport), ["Bearer ok"])
    }

    /// Runs the phase to the end of its fetch run, and returns what was sent.
    private func settled(_ callbacks: [String], transport: FetchStubTransport) async throws -> [String] {
        let harness = try await harness(callbacks, transport: transport)
        defer { harness.processor.shutdown() }
        try await leave(harness)
        await waitUntil { !harness.completions.values.isEmpty && transport.performed.count >= 2 }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(harness.completions.values, [.failed], "a run exceeded the budget")
        return sent(transport)
    }

    func testTheSynchronousSendsAndTheRunsShareTheActionBudgetOfAPhase() async throws {
        let transport = FetchStubTransport()
        let sends = try await settled([
            Self.send("sync"), Self.fetch("first", then: Self.send("first")), Self.fetch("second", then: Self.send("second")),
        ], transport: transport)

        XCTAssertEqual(sends.count, 2)
        XCTAssertTrue(sends.contains("Bearer sync"))
        XCTAssertEqual(transport.fetched.map(\.path).sorted(), ["/first", "/second"])
    }

    func testSeveralRunsShareTheActionBudgetOfAPhase() async throws {
        let transport = FetchStubTransport { $0.path == "/fail" ? .failed : .response(status: 200, body: Data()) }
        let sends = try await settled([
            Self.fetch("fail", then: Self.send("failed")), Self.fetch("first", then: Self.send("first")),
            Self.fetch("second", then: Self.send("second")), Self.fetch("third", then: Self.send("third")),
        ], transport: transport)

        XCTAssertEqual(sends.count, 2)
        XCTAssertFalse(sends.contains("Bearer failed"))
        XCTAssertEqual(transport.fetched.count, 4, "a run over the budget does not stop the others")
    }

    /// Whichever runs first: a run that does not fit sends none of its own, and leaves the room to one that does.
    func testARunThatDoesNotFitTheRestOfTheBudgetSpendsNoneOfIt() async throws {
        let transport = FetchStubTransport()
        let sends = try await settled([
            Self.send("sync"), Self.fetch("two", then: Self.send("two") + Self.send("two")),
            Self.fetch("one", then: Self.send("one")),
        ], transport: transport)

        XCTAssertEqual(sends, ["Bearer one", "Bearer sync"])
    }

    func testAWithdrawnConsentOrAChangedGenerationStopsTheRemainingRuns() async throws {
        for isConsentWithdrawn in [true, false] {
            let consent = OSAllocatedUnfairLock(initialState: true)
            let transport = FetchStubTransport()
            let harness = try await harness([Self.fetch("first"), Self.fetch("second")], transport: transport,
                                            hasCaptureConsent: { consent.withLock { $0 } })
            defer { harness.processor.shutdown() }
            let store = harness.store
            transport.setHandler { _ in
                if isConsentWithdrawn {
                    consent.withLock { $0 = false }
                } else {
                    _ = try? await store.revokeAll()
                }
                return .response(status: 200, body: Data())
            }

            try await leave(harness)
            await waitUntil { !harness.completions.values.isEmpty }

            XCTAssertEqual(harness.completions.values, [.failed], "consent withdrawn: \(isConsentWithdrawn)")
            XCTAssertEqual(transport.fetched.count, 1, "consent withdrawn: \(isConsentWithdrawn)")
            try FileManager.default.removeItem(at: directory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }
}
