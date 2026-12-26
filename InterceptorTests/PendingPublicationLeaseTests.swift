//
//  PendingPublicationLeaseTests.swift
//  InterceptorTests
//
//  A lease of a grant publication, once lapsed, never comes back: not by a wall clock set back, nor restored.
//

import AutomationCore
@testable import Interceptor
import NIOPosix
import os
import XCTest

final class PendingPublicationLeaseTests: XCTestCase {
    /// The two clocks of a store, each moved only by the test.
    private final class Clocks: Sendable {
        private let start = ContinuousClock.now
        private let state = OSAllocatedUnfairLock(initialState: (wall: TimeInterval(100), elapsed: Duration.zero))

        var wall: Date { Date(timeIntervalSince1970: state.withLock { $0.wall }) }
        var monotonic: ContinuousClock.Instant { start.advanced(by: state.withLock { $0.elapsed }) }

        func set(_ wall: TimeInterval) {
            state.withLock { $0.wall = wall }
        }

        func elapse(_ seconds: Int) {
            state.withLock { $0.elapsed += .seconds(seconds) }
        }
    }

    private static let publicationsKey = "pendingRevocationGrantPublications"
    private var suite = ""

    override func setUp() {
        suite = "InterceptorTests.\(UUID().uuidString)"
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    private func store(_ clocks: Clocks, onSynchronize: @escaping @Sendable () -> Void = {}) throws -> PendingRevocationStore {
        try PendingRevocationStore(
            fileURL: URL.temporaryDirectory.appending(path: "\(suite).json"),
            defaults: XCTUnwrap(UserDefaults(suiteName: suite)),
            now: { clocks.wall }, monotonicNow: { clocks.monotonic }, willSynchronizeLeases: onSynchronize,
        )
    }

    /// The leases as another process reads them.
    private func leases() -> [String: Double] {
        UserDefaults(suiteName: suite)?.dictionary(forKey: Self.publicationsKey) as? [String: Double] ?? [:]
    }

    private func assertDead(_ token: UUID, of store: PendingRevocationStore, line: UInt = #line) {
        // Asked once, so that a lapse is noticed, and then recorded.
        _ = store.permitStamp
        store.drainLapseMarks()
        XCTAssertFalse(store.isGrantPublicationInProgress, line: line)
        XCTAssertNotNil(store.permitStamp, line: line)
        XCTAssertThrowsError(try store.verifyGrantPublicationLease(token), line: line) {
            XCTAssertEqual($0 as? GrantPublicationError, .leaseExpired, line: line)
        }
    }

    func testALeaseSeenExpiredStaysDeadWhenTheClockIsSetBackIntoIt() throws {
        let clocks = Clocks()
        let store = try store(clocks)
        let token = store.beginGrantPublication()
        XCTAssertEqual(leases(), [token.uuidString: 115])

        clocks.set(116)
        XCTAssertNil(store.permitStamp, "refused until the lapse is recorded")
        store.drainLapseMarks()
        XCTAssertNotNil(store.permitStamp, "the gate opens")
        XCTAssertEqual(leases(), [:])
        clocks.set(110)
        assertDead(token, of: store)
        XCTAssertEqual(leases(), [:])
    }

    func testALeaseSeenBeforeItsStartStaysDeadWhenTheClockIsRestored() throws {
        let clocks = Clocks()
        let store = try store(clocks)
        let token = store.beginGrantPublication()

        clocks.set(50)
        XCTAssertNil(store.permitStamp)
        store.drainLapseMarks()
        XCTAssertNotNil(store.permitStamp)
        clocks.set(101)
        assertDead(token, of: store)
    }

    func testALeaseRefusedForTheClockIsRefusedOnceItIsRestored() throws {
        let clocks = Clocks()
        let store = try store(clocks)
        let token = store.beginGrantPublication()

        clocks.set(50)
        XCTAssertThrowsError(try store.verifyGrantPublicationLease(token))
        clocks.set(101)
        assertDead(token, of: store)
    }

    /// The wall clock reads as if little time had passed, and nothing looked at the lease while it ran out.
    func testAWritersOwnLeaseEndsOnTheMonotonicClockToo() throws {
        let clocks = Clocks()
        let store = try store(clocks)
        let token = store.beginGrantPublication()
        clocks.elapse(10)
        try store.verifyGrantPublicationLease(token)
        clocks.elapse(10)
        try store.verifyGrantPublicationLease(token)

        clocks.elapse(16)
        clocks.set(110)
        assertDead(token, of: store)
        XCTAssertEqual(leases(), [:])
    }

    /// The tunnel reads the leases of the app. It may not rewrite them under it, and still keeps a lapsed one dead.
    func testAnotherProcessesLeaseStaysDeadAndIsNotRewritten() throws {
        let clocks = Clocks()
        let store = try store(clocks)
        let foreign = UUID()
        UserDefaults(suiteName: suite)?.set([foreign.uuidString: 115.0], forKey: Self.publicationsKey)
        XCTAssertTrue(store.isGrantPublicationInProgress)

        clocks.set(116)
        XCTAssertNil(store.permitStamp)
        store.drainLapseMarks()
        XCTAssertNotNil(store.permitStamp)
        clocks.set(110)
        assertDead(foreign, of: store)
        XCTAssertEqual(leases(), [foreign.uuidString: 115])

        // The next publication of the writing process clears it away.
        store.endGrantPublication(store.beginGrantPublication())
        XCTAssertEqual(leases(), [:])
    }

    /// The writer stalls while its renewed lease is persisted, past that lease or until another process found it
    /// lapsed.
    func testALeaseThatLapsesWhileItsRenewalIsPersistedPublishesNothing() throws {
        for isMarkedElsewhere in [false, true] {
            let label = isMarkedElsewhere ? "marked by another process" : "outlasted"
            let clocks = Clocks()
            let isStalling = OSAllocatedUnfairLock(initialState: false)
            let suite = suite
            let store = try store(clocks) {
                guard isStalling.withLock({ $0 }) else { return }
                if isMarkedElsewhere {
                    let defaults = UserDefaults(suiteName: suite)
                    for (token, expiry) in defaults?.dictionary(forKey: Self.publicationsKey) as? [String: Double] ?? [:] {
                        defaults?.set(true, forKey: "pendingRevocationLapsedPublication.\(token).\(expiry)")
                    }
                } else {
                    clocks.elapse(16)
                }
            }
            let directory = URL.temporaryDirectory.appending(path: "LeasePersistence-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: directory) }
            let activationURL = directory.appending(path: "active.json")
            let coordinator = InstallationCoordinator(catalogURL: directory.appending(path: "catalog.json"),
                                                      activationURL: activationURL)
            let package = try PluginPackage.validate(AutomationTemplate.packageBytes(name: "Stalled"))
            let imported = try coordinator.importLocal(
                package.bytes, expectedSelectionGeneration: coordinator.state().selectionGeneration,
            )
            let token = store.beginGrantPublication()
            let before = try Data(contentsOf: activationURL)
            // Only the ask with the document staged stalls, the one right before the rename.
            let asks = OSAllocatedUnfairLock(initialState: 0)
            let fenced = coordinator.fenced {
                let ask = asks.withLock { $0 += 1; return $0 }
                if ask == 2 {
                    isStalling.withLock { $0 = true }
                }
                try store.verifyGrantPublicationLease(token)
            }

            XCTAssertThrowsError(try fenced.activate(
                revisionID: XCTUnwrap(imported.installed.first).id,
                expectedSelectionGeneration: imported.selectionGeneration,
                approval: .init(packageBytes: package.bytes, expectedGrantGeneration: imported.activation.generation),
                captureConsent: { true },
            ), label) {
                XCTAssertEqual($0 as? GrantPublicationError, .leaseExpired, label)
            }
            XCTAssertEqual(asks.withLock { $0 }, 2, label)
            XCTAssertEqual(try Data(contentsOf: activationURL), before, label)
            isStalling.withLock { $0 = false }
            XCTAssertThrowsError(try store.verifyGrantPublicationLease(token), "\(label): dead from then on")
            store.endGrantPublication(token)
        }
    }

    /// Asking on an event loop only looks: the mark of a lapsed lease is written elsewhere, however long that takes.
    func testAskingOnAnEventLoopDoesNotWaitForTheMarkToBeWritten() throws {
        let clocks = Clocks()
        let isStalling = OSAllocatedUnfairLock(initialState: false)
        let stalled = DispatchSemaphore(value: 0), resume = DispatchSemaphore(value: 0)
        let store = try store(clocks) {
            guard isStalling.withLock({ $0 }) else { return }
            stalled.signal()
            // Bounded, so that a failure cannot hang.
            _ = resume.wait(timeout: .now() + 10)
        }
        let token = store.beginGrantPublication()
        clocks.set(116)
        isStalling.withLock { $0 = true }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { try? group.syncShutdownGracefully() }
        let loop = group.next()
        // The stamp as asked on the loop, which has to go on to its next task.
        func ask(line: UInt = #line) -> String? {
            let answer = OSAllocatedUnfairLock<String?>(initialState: "not asked")
            let heartbeat = XCTestExpectation(description: "the loop goes on")
            loop.execute {
                let stamp = store.permitStamp
                answer.withLock { $0 = stamp }
            }
            loop.execute { heartbeat.fulfill() }
            XCTAssertEqual(XCTWaiter().wait(for: [heartbeat], timeout: 2), .completed, line: line)
            return answer.withLock { $0 }
        }

        XCTAssertNil(ask())
        XCTAssertEqual(stalled.wait(timeout: .now() + 5), .success, "the mark is being written")
        XCTAssertNil(ask())
        clocks.set(110)
        XCTAssertNil(ask(), "refused from memory, although the clock is back within the lease")
        XCTAssertEqual(leases(), [token.uuidString: 115])

        isStalling.withLock { $0 = false }
        resume.signal()
        store.drainLapseMarks()
        XCTAssertNotNil(ask())
        XCTAssertEqual(leases(), [:])
        assertDead(token, of: store)
    }

    /// Read in the other order, a lease written between the two reads would end too far ahead of the older time.
    func testALeaseWrittenWhileTheClockIsReadIsNotTakenForOneOfTheFuture() throws {
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let suite = suite
        let store = try PendingRevocationStore(
            fileURL: URL.temporaryDirectory.appending(path: "\(suite).json"),
            defaults: XCTUnwrap(UserDefaults(suiteName: suite)),
            now: {
                let read = reads.withLock { $0 += 1; return $0 }
                if read == 1 {
                    UserDefaults(suiteName: suite)?.set([UUID().uuidString: 115.5], forKey: Self.publicationsKey)
                }
                return Date(timeIntervalSince1970: read == 1 ? 100 : 101)
            },
        )

        _ = store.isGrantPublicationInProgress
        XCTAssertTrue(store.isGrantPublicationInProgress)
    }
}
