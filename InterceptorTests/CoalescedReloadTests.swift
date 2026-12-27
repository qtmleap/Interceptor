//
//  CoalescedReloadTests.swift
//  InterceptorTests
//
//  A busy history queues one trailing reload instead of cancelling the one in flight.
//

@testable import Interceptor
import XCTest

@MainActor
final class CoalescedReloadTests: XCTestCase {
    func testRequestsDuringALoadCollapseIntoOneTrailingLoad() async {
        let signal = ReloadSignal()
        let gate = FetchGate()
        var started = 0
        var finished = 0
        var cancelled = false
        let task = Task {
            await signal.run {
                started += 1
                await gate.wait()
                cancelled = cancelled || Task.isCancelled
                finished += 1
            }
        }
        await settle { started == 1 }
        for _ in 0 ..< 5 {
            signal.request()
        }
        XCTAssertEqual(started, 1, "Loads never overlap")

        await gate.open()
        await settle { finished == 2 }
        // Long enough for a third load to start, were one queued.
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertEqual(started, 2)
        XCTAssertFalse(cancelled, "A newer request never cancels the load in flight")
        task.cancel()
        await task.value
    }

    func testALaterRequestLoadsAgain() async {
        let signal = ReloadSignal()
        var loads = 0
        let task = Task { await signal.run { loads += 1 } }
        await settle { loads == 1 }

        signal.request()
        await settle { loads == 2 }

        XCTAssertEqual(loads, 2)
        task.cancel()
        await task.value
    }

    private func settle(_ condition: () -> Bool) async {
        for _ in 0 ..< 500 where !condition() {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition())
    }
}
