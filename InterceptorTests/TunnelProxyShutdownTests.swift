//
//  TunnelProxyShutdownTests.swift
//  InterceptorTests
//
//  A stop takes the proxy down without waiting for a stalled start, and overlapping stops keep their own deadlines.
//

@testable import Interceptor
import os
import XCTest

final class TunnelProxyShutdownTests: XCTestCase, @unchecked Sendable {
    /// Like `MITM`, `stop` ends whichever run is current, so a late one would take down the wrong run.
    private final class Proxy: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (running: String?.none, events: [String]()))
        var events: [String] { state.withLock { $0.events } }
        var running: String? { state.withLock { $0.running } }

        func start(_ run: String) {
            state.withLock { $0.running = run; $0.events.append("start \(run)") }
        }

        func stop() {
            state.withLock { state in
                guard let run = state.running else { return }
                state.running = nil
                state.events.append("stop \(run)")
            }
        }

        func note(_ event: String) {
            state.withLock { $0.events.append(event) }
        }

        func waitFor(_ event: String) async {
            for _ in 0 ..< 500 {
                if events.contains(event) { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("never happened: \(event)")
        }
    }

    /// A start that has its proxy running and is then suspended, as in `setTunnelNetworkSettings`.
    private func stalledStart(_ lifecycle: TunnelLifecycle, _ proxy: Proxy, settings: FetchGate,
                              stopping: FetchGate? = nil) async -> TunnelLifecycle.Start
    {
        let start = lifecycle.start { ticket in
            proxy.start("A")
            lifecycle.attachProxy(ticket) {
                await stopping?.wait()
                proxy.stop()
            }
            proxy.note("settings A")
            await settings.wait()
            proxy.note("resumed A")
        }
        await proxy.waitFor("settings A")
        return start
    }

    func testAStopTakesTheProxyDownWhileTheStartIsStillStalled() async {
        let lifecycle = TunnelLifecycle()
        let proxy = Proxy()
        let settings = FetchGate()
        _ = await stalledStart(lifecycle, proxy, settings: settings)
        let started = ContinuousClock.now

        async let finished = lifecycle.stopAndWait(until: started + .seconds(3), flushDiagnostics: { _ in }, cleanup: {
            proxy.note("cleanup")
        })
        await proxy.waitFor("stop A")

        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1), "not held back until the deadline")
        XCTAssertFalse(proxy.events.contains("cleanup"), "the cleanup keeps its place behind the start")
        let next = lifecycle.start { _ in proxy.start("B") }
        await settings.open()
        let didFinish = await finished
        try? await next.task.value

        XCTAssertTrue(didFinish)
        XCTAssertEqual(proxy.events, ["start A", "settings A", "stop A", "resumed A", "cleanup", "start B"])
        XCTAssertEqual(proxy.running, "B")
    }

    func testAStopThatRunsOutOfTimeHasAlreadyAskedForTheProxyShutdown() async {
        let lifecycle = TunnelLifecycle()
        let proxy = Proxy()
        let settings = FetchGate()
        let start = await stalledStart(lifecycle, proxy, settings: settings)

        let finished = await lifecycle.stopAndWait(until: .now + .seconds(1), flushDiagnostics: { _ in }, cleanup: {})

        XCTAssertFalse(finished)
        XCTAssertNil(proxy.running)
        await settings.open()
        _ = await start.task.result
    }

    func testANewerStartWaitsUntilTheReplacedProxyIsDown() async {
        let lifecycle = TunnelLifecycle()
        let proxy = Proxy()
        let settings = FetchGate()
        let stopping = FetchGate()
        _ = await stalledStart(lifecycle, proxy, settings: settings, stopping: stopping)

        let next = lifecycle.start { _ in proxy.start("B") }
        await settings.open()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertNil(proxy.events.first { $0 == "start B" }, "the shutdown of A would take down B")
        await stopping.open()
        try? await next.task.value

        XCTAssertEqual(proxy.events, ["start A", "settings A", "resumed A", "stop A", "start B"])
        XCTAssertEqual(proxy.running, "B")
    }

    func testAProxyThatHangsInItsShutdownDoesNotKeepTheCleanupFromRunning() async {
        let lifecycle = TunnelLifecycle()
        let proxy = Proxy()
        let settings = FetchGate()
        let stopping = FetchGate()
        await settings.open()
        let start = await stalledStart(lifecycle, proxy, settings: settings, stopping: stopping)
        _ = await start.task.result

        let finished = await lifecycle.stopAndWait(until: .now + .seconds(1), flushDiagnostics: { _ in }, cleanup: {
            proxy.note("cleanup")
        })

        XCTAssertFalse(finished)
        XCTAssertTrue(proxy.events.contains("cleanup"))
        await stopping.open()
        await proxy.waitFor("stop A")
    }

    func testAFailedOrStaleStartKeepsItsOwnTeardown() async {
        let lifecycle = TunnelLifecycle()
        let shutdowns = Proxy()
        let ticket = lifecycle.start { _ in }.ticket
        XCTAssertTrue(lifecycle.attachProxy(ticket) { shutdowns.note("shutdown") })
        lifecycle.invalidate(ticket)
        await lifecycle.stop {}?.value

        XCTAssertFalse(lifecycle.attachProxy(ticket) { shutdowns.note("shutdown") })
        await lifecycle.stop {}?.value

        XCTAssertEqual(shutdowns.events, [])
    }

    /// Two stops behind one stalled start: the second one, with more time, arrives while the first still waits.
    func testAnOverlappingStopDoesNotPushTheFlushOfAnEarlierOnePastItsDeadline() async {
        let lifecycle = TunnelLifecycle()
        let gate = FetchGate()
        let start = lifecycle.start { _ in await gate.wait() }
        let flush = OSAllocatedUnfairLock(initialState: Duration?.none)
        let started = ContinuousClock.now

        async let first = lifecycle.stopAndWait(until: started + .seconds(1), flushDiagnostics: { timeout in
            flush.withLock { $0 = timeout }
            // The queue of the diagnostics is blocked, so the flush takes all it was given.
            Thread.sleep(forTimeInterval: timeout / .seconds(1))
        }, cleanup: {})
        while lifecycle.isCurrent(start.ticket) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        async let second = lifecycle.stopAndWait(until: started + .seconds(3), flushDiagnostics: { _ in }, cleanup: {})

        let didFirstFinish = await first
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1.2))
        XCTAssertLessThanOrEqual(flush.withLock { $0 } ?? .seconds(10), TunnelLifecycle.flushReserve)
        XCTAssertFalse(didFirstFinish)
        await gate.open()
        _ = await second
    }

    func testTheSharedCleanupKeepsTheEarliestDeadlineThatIsStillWaitedFor() async {
        let lifecycle = TunnelLifecycle()
        let gate = FetchGate()
        let start = lifecycle.start { _ in await gate.wait() }
        let budget = OSAllocatedUnfairLock(initialState: Duration?.none)
        let started = ContinuousClock.now

        async let first = lifecycle.stopAndWait(until: started + .seconds(2), flushDiagnostics: { _ in }, cleanup: {
            budget.withLock { $0 = lifecycle.budget(.seconds(30)) }
        })
        while lifecycle.isCurrent(start.ticket) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        async let second = lifecycle.stopAndWait(until: started + .seconds(20), flushDiagnostics: { _ in }, cleanup: {})
        try? await Task.sleep(for: .milliseconds(100))
        await gate.open()
        _ = await (first, second)

        XCTAssertLessThanOrEqual(budget.withLock { $0 } ?? .seconds(30), .seconds(2))
    }

    func testAStopThatHasReturnedDoesNotUseUpTheTimeOfALaterOne() async {
        let lifecycle = TunnelLifecycle()
        let gate = FetchGate()
        _ = lifecycle.start { _ in await gate.wait() }
        let budget = OSAllocatedUnfairLock(initialState: Duration?.none)

        let didFirstFinish = await lifecycle.stopAndWait(until: .now + .milliseconds(600), flushDiagnostics: { _ in }, cleanup: {
            budget.withLock { $0 = lifecycle.budget(.seconds(3)) }
        })
        XCTAssertFalse(didFirstFinish)
        // Past the deadline of the first one before the second arrives.
        try? await Task.sleep(for: .milliseconds(700))
        async let second = lifecycle.stopAndWait(until: .now + .seconds(20), flushDiagnostics: { _ in }, cleanup: {})
        try? await Task.sleep(for: .milliseconds(100))
        await gate.open()
        let didSecondFinish = await second

        XCTAssertTrue(didSecondFinish)
        XCTAssertEqual(budget.withLock { $0 }, .seconds(3))
    }
}
