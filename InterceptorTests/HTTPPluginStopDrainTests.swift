//
//  HTTPPluginStopDrainTests.swift
//  InterceptorTests
//
//  A tunnel stop waits for both plugin dispatchers together, within one deadline.
//

import AutomationCore
@testable import Interceptor
import MudmouthHTTPHooks
import os
import XCTest

final class HTTPPluginStopDrainTests: XCTestCase, @unchecked Sendable {
    /// Holds the completion callback of a dispatcher, which is not drained until it returns.
    private final class Stall: @unchecked Sendable {
        private let isEntered = OSAllocatedUnfairLock(initialState: false)
        private let released = DispatchSemaphore(value: 0)

        func hold() {
            isEntered.withLock { $0 = true }
            // Bounded, so that a failure cannot hang.
            _ = released.wait(timeout: .now() + 20)
        }

        func release() {
            released.signal()
        }

        func waitUntilHeld() async {
            for _ in 0 ..< 500 {
                if isEntered.withLock({ $0 }) { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("the callback was never entered")
        }
    }

    /// A processor shut down with one legacy send and one fetch run whose callbacks have not returned.
    private func stalledProcessor(outbound: Stall, fetch: Stall) async throws -> HTTPPluginProcessor {
        let directory = URL.temporaryDirectory.appending(path: "StopDrain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let package = try OutboundAppFixtures.package(callback: """
        if(r.body.accessToken==='fetch'){return (async()=>{await fetch('https://secondary.example.com/profile');})();}
        Interceptor.send('profile',{headers:{authorization:'Bearer x'}});
        """)
        let (store, revisions) = try await AutomationFixtures.activationContext(
            packages: [package], activationURL: directory.appending(path: "active.json"),
        )
        var snapshot = try await store.snapshot()
        for revision in revisions {
            snapshot = try await store.activate(revision.package, revisionID: revision.id, expectedGeneration: snapshot.generation)
        }
        let processor = HTTPPluginProcessor(store: store, snapshot: snapshot, hasCaptureConsent: { true },
                                            outboundTransport: FetchStubTransport(),
                                            outboundObserver: { _, _ in outbound.hold() }, fetchObserver: { _ in fetch.hold() })
        let request = HTTPPluginRequest(id: UUID(), method: "GET", host: "api.example.com", path: "/credentials",
                                        headers: [:], body: Data())
        for (token, stall) in [("send", outbound), ("fetch", fetch)] {
            let response = HTTPPluginResponse(status: 200, headers: [:], body: Data("{\"accessToken\":\"\(token)\"}".utf8))
            _ = try await processor.process(.responseLeave, request: request, response: response)
            await stall.waitUntilHeld()
        }
        processor.shutdown()
        return processor
    }

    func testStalledDispatchersShareOneDeadline() async throws {
        let outbound = Stall(), fetch = Stall()
        defer {
            outbound.release()
            fetch.release()
        }
        let processor = try await stalledProcessor(outbound: outbound, fetch: fetch)

        var started = ContinuousClock.now
        let drainedShortly = await processor.waitUntilStopped(timeout: 0.5)

        XCTAssertFalse(drainedShortly)
        XCTAssertLessThan(ContinuousClock.now - started, .milliseconds(900), "one deadline, not one for each")

        // The default is what `TunnelLifecycle` budgets for.
        started = .now
        let drainedByDefault = await processor.waitUntilStopped()

        XCTAssertFalse(drainedByDefault)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(4))
    }

    func testDelayedDispatchersDrainTogether() async throws {
        let outbound = Stall(), fetch = Stall()
        let processor = try await stalledProcessor(outbound: outbound, fetch: fetch)

        let started = ContinuousClock.now
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) {
            outbound.release()
            fetch.release()
        }
        let drained = await processor.waitUntilStopped()

        XCTAssertTrue(drained)
        XCTAssertGreaterThanOrEqual(ContinuousClock.now - started, .milliseconds(250))
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1.5))
    }

    /// A start that is slow to end and stages that take their time share the deadline of the stop.
    func testAStopBehindADelayedStartDrainsWithinOneDeadline() async throws {
        let outbound = Stall(), fetch = Stall()
        defer {
            outbound.release()
            fetch.release()
        }
        let processor = try await stalledProcessor(outbound: outbound, fetch: fetch)
        let lifecycle = TunnelLifecycle()
        // Ignores cancellation, as the calls of the system do.
        _ = lifecycle.start { _ in await Task { try? await Task.sleep(for: .seconds(1)) }.value }
        let timeouts = OSAllocatedUnfairLock(initialState: (drain: TimeInterval?.none, flush: Duration?.none))
        let started = ContinuousClock.now

        let finished = await lifecycle.stopAndWait(until: started + .seconds(2), flushDiagnostics: { _ in }) {
            _ = await lifecycle.cleanUp(
                stopProxy: { try? await Task.sleep(for: .milliseconds(300)) },
                drainPlugins: { timeout in
                    timeouts.withLock { $0.drain = timeout }
                    return await processor.waitUntilStopped(timeout: timeout)
                },
                flushDiagnostics: { timeout in timeouts.withLock { $0.flush = timeout } },
            )
        }

        XCTAssertTrue(finished)
        // Left to themselves, the stages would have taken 1 s + 0.3 s + 3 s.
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(2))
        let recorded = timeouts.withLock { $0 }
        XCTAssertLessThanOrEqual(try XCTUnwrap(recorded.drain), 0.2)
        XCTAssertGreaterThan(try XCTUnwrap(recorded.flush), .zero)
    }
}
