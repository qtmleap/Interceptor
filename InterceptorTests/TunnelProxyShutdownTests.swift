//
//  TunnelProxyShutdownTests.swift
//  InterceptorTests
//
//  A stop takes the proxy down without waiting for a stalled start, and overlapping stops keep their own deadlines.
//

@testable import Interceptor
@testable import Mudmouth
import NIOCore
import NIOPosix
import NIOSSL
import os
import X509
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

    /// Suspended between the successful return of the proxy start and the submission of the network settings.
    func testARunOvertakenOnceItsProxyIsUpSubmitsNoSettings() async {
        enum Interruption: CaseIterable {
            case none, stop, newerStart, runCancelled, consentWithdrawn
            /// While consent is read, which stays granted, and while the admitted settings are being submitted.
            case stopReadingConsent, newerStartReadingConsent, stopSubmitting
        }
        for interruption in Interruption.allCases {
            let lifecycle = TunnelLifecycle()
            let proxy = Proxy()
            let gate = FetchGate()
            let run = MITM.makeRunHandle()
            let consent = OSAllocatedUnfairLock(initialState: true)
            let start = lifecycle.start { ticket in
                XCTAssertTrue(lifecycle.attachProxy(ticket, run: run))
                try await lifecycle.startProxyThenSubmitSettings(
                    ticket, run: run,
                    requireConsent: {
                        if interruption == .stopReadingConsent { _ = lifecycle.stop {} }
                        if interruption == .newerStartReadingConsent { _ = lifecycle.start { _ in } }
                        if !consent.withLock({ $0 }) { throw CaptureAuthorization.Failure.consentRequired }
                    },
                    startProxy: { proxy.start("A"); await gate.wait() },
                    submitSettings: {
                        proxy.note("settings A")
                        if interruption == .stopSubmitting { _ = lifecycle.stop {} }
                    },
                )
            }
            await proxy.waitFor("start A")
            switch interruption {
                case .none, .stopReadingConsent, .newerStartReadingConsent, .stopSubmitting: break
                case .stop: _ = lifecycle.stop {}
                case .newerStart: _ = lifecycle.start { _ in }
                case .runCancelled: run.cancel()
                case .consentWithdrawn: consent.withLock { $0 = false }
            }
            await gate.open()
            let result = await start.task.result

            let isSubmitted = interruption == .none || interruption == .stopSubmitting
            XCTAssertEqual(proxy.events.contains("settings A"), isSubmitted, "\(interruption)")
            XCTAssertEqual((try? result.get()) != nil, interruption == .none, "\(interruption)")
            await lifecycle.stop {}?.value
        }
    }

    // MARK: - The handle of a real proxy run

    private enum Point: CaseIterable {
        /// Registered, but the proxy has not been asked to start.
        case beforeStart
        /// The start has taken the handle; its bind waits for the event loop.
        case duringBind
        /// The port is bound, but the start has not returned.
        case afterBind
    }

    private func serverContext() throws -> NIOSSLContext {
        let key = Certificate.PrivateKey.default
        let authority = try CAIdentity(privateKey: key, certificate: Certificate(key))
        let site = try Mudmouth.siteKeyPair(hosts: ["api.example.com"], issuer: authority)
        return try NIOSSLContext(configuration: .makeServerConfiguration(
            certificateChain: [.certificate(NIOSSLCertificate(bytes: site.certificate.derBytes, format: .der))],
            privateKey: .privateKey(NIOSSLPrivateKey(bytes: site.privateKey.derBytes, format: .der)),
        ))
    }

    private func freePort(_ group: any EventLoopGroup) async throws -> Int {
        let channel = try await ServerBootstrap(group: group).bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(channel.localAddress?.port)
        try await channel.close().get()
        return port
    }

    /// Stops, or replaces, a start at `point` the way the provider wires it, and then starts the next run.
    private func interrupt(at point: Point, byReplacing: Bool) async throws {
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let context = try serverContext()
        let port = try await freePort(group)
        let lifecycle = TunnelLifecycle()
        let reached = XCTestExpectation(description: "at \(point)")
        let gate = FetchGate()
        let loopHeld = DispatchSemaphore(value: 0)
        let binds = OSAllocatedUnfairLock(initialState: 0)
        let proxy = LocalHTTPProxy(group: group, isConsentGranted: { true }, didBind: {
            let bind = binds.withLock { $0 += 1; return $0 }
            if point == .afterBind, bind == 1 {
                reached.fulfill()
                await gate.wait()
            }
        })
        let handle = MITM.makeRunHandle()

        let first = lifecycle.start { ticket in
            XCTAssertTrue(lifecycle.attachProxy(ticket, run: handle))
            if point == .beforeStart {
                reached.fulfill()
                await gate.wait()
            }
            _ = try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: handle)
        }
        if point == .duringBind {
            // Bounded, so that a failure cannot hang.
            group.next().execute { _ = loopHeld.wait(timeout: .now() + 10) }
            for _ in 0 ..< 500 where !handle.isAttached {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertTrue(handle.isAttached)
        } else {
            await fulfillment(of: [reached], timeout: 5)
        }

        let next: TunnelLifecycle.Start?
        let stop: Task<Void, Never>?
        if byReplacing {
            let replacement = MITM.makeRunHandle()
            next = lifecycle.start { ticket in
                XCTAssertTrue(lifecycle.attachProxy(ticket, run: replacement))
                _ = try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: replacement)
            }
            stop = nil
        } else {
            next = nil
            stop = lifecycle.stop {}
        }
        // Before anything is awaited.
        XCTAssertTrue(handle.isCancelled, "\(point)")

        loopHeld.signal()
        await gate.open()
        let result = await first.task.result
        XCTAssertThrowsError(try result.get(), "\(point)") { XCTAssertTrue($0 is CancellationError, "\($0)") }
        await stop?.value

        if let next {
            try await next.task.value
        } else {
            let following = MITM.makeRunHandle()
            let start = lifecycle.start { ticket in
                XCTAssertTrue(lifecycle.attachProxy(ticket, run: following))
                _ = try await proxy.start(port: port, allowedHosts: [], serverContext: context, runHandle: following)
            }
            try await start.task.value
        }
        // The stale handle cannot reach the run that followed, which holds the port of the interrupted one.
        await handle.stop()
        let client = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: port).get()
        try await client.close().get()
        if point == .beforeStart {
            XCTAssertEqual(binds.withLock { $0 }, 1, "only the following run bound")
        }

        await lifecycle.stop {}?.value
        do {
            let stale = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: port).get()
            try? await stale.close().get()
            XCTFail("\(point): a listener survived the last stop")
        } catch {}
        try await group.shutdownGracefully()
    }

    func testAStopAtAnyPointOfTheProxyStartLeavesNoRunBehind() async throws {
        for point in Point.allCases {
            try await interrupt(at: point, byReplacing: false)
        }
    }

    func testANewerStartAtAnyPointOfTheProxyStartReplacesItsRunAlone() async throws {
        for point in Point.allCases {
            try await interrupt(at: point, byReplacing: true)
        }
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
