//
//  PendingPublicationLeaseTests.swift
//  InterceptorTests
//
//  A lease of a grant publication, once lapsed, never comes back: not by a wall clock set back, nor restored.
//

@testable import Interceptor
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

    private func store(_ clocks: Clocks) throws -> PendingRevocationStore {
        try PendingRevocationStore(
            fileURL: URL.temporaryDirectory.appending(path: "\(suite).json"),
            defaults: XCTUnwrap(UserDefaults(suiteName: suite)),
            now: { clocks.wall }, monotonicNow: { clocks.monotonic },
        )
    }

    /// The leases as another process reads them.
    private func leases() -> [String: Double] {
        UserDefaults(suiteName: suite)?.dictionary(forKey: Self.publicationsKey) as? [String: Double] ?? [:]
    }

    private func assertDead(_ token: UUID, of store: PendingRevocationStore, line: UInt = #line) {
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
        XCTAssertNotNil(store.permitStamp)
        clocks.set(110)
        assertDead(foreign, of: store)
        XCTAssertEqual(leases(), [foreign.uuidString: 115])

        // The next publication of the writing process clears it away.
        store.endGrantPublication(store.beginGrantPublication())
        XCTAssertEqual(leases(), [:])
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
