@testable import Interceptor
import XCTest

private actor Gate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() { open = true; waiters.forEach { $0.resume() }; waiters = [] }
}

private actor Log {
    private(set) var events: [String] = []
    func add(_ event: String) { events.append(event) }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.lock(); defer { lock.unlock() }; return count }
    func hit() { lock.lock(); count += 1; lock.unlock() }
}

final class TunnelLifecycleTests: XCTestCase {
    func testStopBeforeInstallInvalidatesTicketAndShutsDownLateProcessor() async {
        let lifecycle = TunnelLifecycle()
        let ticket = lifecycle.start { _ in }.ticket
        let stop = lifecycle.stop {}
        XCTAssertFalse(lifecycle.isCurrent(ticket))
        let shutdowns = Flag()
        XCTAssertFalse(lifecycle.attach(ticket) { shutdowns.hit() })
        XCTAssertEqual(shutdowns.calls, 1)
        await stop?.value
    }

    func testStartsRunInInvocationOrderAndOldFailureCleansUpBeforeNewGlobalStart() async {
        let lifecycle = TunnelLifecycle()
        let log = Log()
        let gate = Gate()
        let startA = lifecycle.start { a in
            await log.add("A.start")
            await gate.wait()
            lifecycle.invalidate(a)
            await log.add("A.cleanup")
            throw CancellationError()
        }
        let a = startA.ticket
        let startB = lifecycle.start { _ in await log.add("B.start") }
        let b = startB.ticket
        XCTAssertFalse(lifecycle.isCurrent(a))
        XCTAssertTrue(lifecycle.isCurrent(b))
        try? await Task.sleep(nanoseconds: 50_000_000)
        let beforeRelease = await log.events
        XCTAssertEqual(beforeRelease, ["A.start"])
        await gate.release()
        _ = await startA.task.result
        try? await startB.task.value
        let events = await log.events
        XCTAssertEqual(events, ["A.start", "A.cleanup", "B.start"])
        XCTAssertTrue(lifecycle.isCurrent(b), "stale failure cleanup must not invalidate the newer ticket")
    }

    func testSupersedingStartShutsDownOldProcessorImmediately() {
        let lifecycle = TunnelLifecycle()
        let a = lifecycle.start { _ in }.ticket
        let shutdowns = Flag()
        XCTAssertTrue(lifecycle.attach(a) { shutdowns.hit() })
        _ = lifecycle.start { _ in }.ticket
        XCTAssertEqual(shutdowns.calls, 1)
    }

    func testOnlyCurrentTicketCanInstallProcessorOrMonitor() async {
        let lifecycle = TunnelLifecycle()
        let old = lifecycle.start { _ in }.ticket
        let current = lifecycle.start { _ in }.ticket
        let installs = Flag()
        XCTAssertFalse(lifecycle.installIfCurrent(old) { installs.hit() })
        XCTAssertTrue(lifecycle.installIfCurrent(current) { installs.hit() })
        let stop = lifecycle.stop {}
        XCTAssertFalse(lifecycle.installIfCurrent(current) { installs.hit() })
        XCTAssertEqual(installs.calls, 1)
        await stop?.value
    }

    func testStopShutsDownProcessorWhileStartupIsStalledAndDeniesDelivery() async {
        let lifecycle = TunnelLifecycle()
        let gate = Gate()
        let start = lifecycle.start { _ in await gate.wait() }
        let ticket = start.ticket
        let consent: @Sendable () -> Bool = { lifecycle.isCurrent(ticket) }
        let shutdowns = Flag()
        lifecycle.attach(ticket) { shutdowns.hit() }
        XCTAssertTrue(consent())
        let stop = lifecycle.stop {}
        XCTAssertEqual(shutdowns.calls, 1)
        XCTAssertFalse(consent())
        await gate.release()
        try? await start.task.value
        await stop?.value
        XCTAssertEqual(shutdowns.calls, 1)
    }

    func testStaleExpectedStopIsIgnored() async {
        let lifecycle = TunnelLifecycle()
        let old = lifecycle.start { _ in }.ticket
        let new = lifecycle.start { _ in }.ticket
        let ran = Flag()
        XCTAssertNil(lifecycle.stop(expected: old) { ran.hit() })
        XCTAssertTrue(lifecycle.isCurrent(new))
        let stop = lifecycle.stop(expected: new) { ran.hit() }
        XCTAssertNotNil(stop)
        await stop?.value
        XCTAssertEqual(ran.calls, 1)
        XCTAssertFalse(lifecycle.isCurrent(new))
    }

    func testStopCleanupRunsAfterStartBodyAndBeforeNewerStart() async {
        let lifecycle = TunnelLifecycle()
        let log = Log()
        let gate = Gate()
        let a = lifecycle.start { _ in await gate.wait(); await log.add("A") }
        let stop = lifecycle.stop { await log.add("stop") }
        let b = lifecycle.start { _ in await log.add("B") }
        await gate.release()
        await stop?.value
        try? await a.task.value
        try? await b.task.value
        let events = await log.events
        XCTAssertEqual(events, ["A", "stop", "B"])
    }

    func testAStopCancelsTheStartThatIsInFlight() async {
        let lifecycle = TunnelLifecycle()
        let gate = Gate()
        let start = lifecycle.start { _ in
            await gate.release()
            try await Task.sleep(for: .seconds(30))
        }
        await gate.wait()
        let started = ContinuousClock.now

        let finished = await lifecycle.stopAndWait(until: started + .seconds(2), flushDiagnostics: { _ in }, cleanup: {})

        XCTAssertTrue(finished)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        let result = await start.task.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    func testAStopBehindStuckWorkReturnsByItsDeadlineAndKeepsTheOrder() async {
        let lifecycle = TunnelLifecycle()
        let log = Log()
        let gate = Gate()
        // Ignores cancellation, as the calls of the system do.
        let stale = lifecycle.start { _ in await gate.wait(); await log.add("stale") }
        var flushes: [Duration] = []
        let started = ContinuousClock.now

        let finished = await lifecycle.stopAndWait(until: started + .seconds(1), flushDiagnostics: { flushes.append($0) }) {
            await log.add("cleanup")
        }

        XCTAssertFalse(finished)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1))
        XCTAssertEqual(flushes.count, 1, "The diagnostics are written although the cleanup cannot begin")
        XCTAssertGreaterThan(flushes.first ?? .zero, .zero)
        XCTAssertLessThanOrEqual(flushes.first ?? .zero, TunnelLifecycle.flushReserve)

        let next = lifecycle.start { _ in
            // The deadline of the stop is over once a start made after it runs.
            XCTAssertEqual(lifecycle.budget(.seconds(3)), .seconds(3))
            await log.add("next")
        }
        try? await Task.sleep(for: .milliseconds(100))
        let beforeRelease = await log.events
        XCTAssertEqual(beforeRelease, [])
        await gate.release()
        _ = await stale.task.result
        try? await next.task.value
        let events = await log.events
        XCTAssertEqual(events, ["stale", "cleanup", "next"])
    }

    func testAProxyThatDoesNotStopLeavesTimeForTheOtherStagesAndHoldsTheChain() async {
        let lifecycle = TunnelLifecycle()
        let log = Log()
        let gate = Gate()
        let flushed = Flag()
        let started = ContinuousClock.now

        let finished = await lifecycle.stopAndWait(until: started + .seconds(1), flushDiagnostics: { _ in }) {
            _ = await lifecycle.cleanUp(
                stopProxy: { await gate.wait(); await log.add("proxy") },
                drainPlugins: { _ in true },
                flushDiagnostics: { _ in flushed.hit() },
            )
        }

        XCTAssertFalse(finished)
        XCTAssertLessThan(ContinuousClock.now - started, .seconds(1.3))
        XCTAssertEqual(flushed.calls, 1)
        let next = lifecycle.start { _ in await log.add("next") }
        try? await Task.sleep(for: .milliseconds(100))
        let beforeRelease = await log.events
        XCTAssertEqual(beforeRelease, [])
        await gate.release()
        try? await next.task.value
        let events = await log.events
        XCTAssertEqual(events, ["proxy", "next"])
    }

    func testWithoutAStopEveryStageHasItsFullBudget() async {
        let lifecycle = TunnelLifecycle()
        var drains: [TimeInterval] = []
        var flushes: [Duration] = []

        _ = await lifecycle.cleanUp(
            stopProxy: {},
            drainPlugins: { drains.append($0); return true },
            flushDiagnostics: { flushes.append($0) },
        )

        XCTAssertEqual(drains, [3])
        XCTAssertEqual(flushes, [TunnelLifecycle.diagnosticsFlushTimeout])
    }
}
