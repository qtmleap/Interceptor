//
//  HistoryReaderDrainTests.swift
//  InterceptorTests
//
//  A reset waits for the readers of the history, refuses new ones and outdates what they read.
//

@testable import Interceptor
@testable import Mudmouth
import NetworkExtension
import SwiftData
import XCTest

@MainActor
final class HistoryReaderDrainTests: XCTestCase {
    private struct ReadFailure: Error {}

    /// What happened, in order.
    private final class Events {
        var all: [String] = []
        var scans = 0
    }

    private let events = Events()
    private let splatoon = "app.splatoon2.nintendo.net"

    private func makeHistory(_ fixture: TuberoseFixture) -> HistoryStorage {
        fixture.makeHistory(
            reset: { [events] in events.all.append("reset") },
            checkVPNStatus: { [events] in
                events.all.append("tunnel stopped")
                return .status(.disconnected)
            },
        )
    }

    private func makeTuberose(_ fixture: TuberoseFixture, over history: HistoryStorage) -> Tuberose {
        Tuberose(
            store: SSLProxyingListStore(defaults: fixture.preferences),
            storage: fixture.storage,
            consentStore: fixture.consentStore,
            preferences: fixture.preferences,
            pendingRevocations: fixture.pendingRevocations,
            diagnostics: fixture.diagnostics,
            vpn: fixture.vpn.source,
            historyStorage: { history },
            captureFailures: fixture.failures.source,
            tokenDeletionJournal: fixture.tokenDeletionJournal, observeLifecycle: false,
        )
    }

    /// Lets the tasks already queued on the main actor run as far as they can.
    private func settle() async {
        for _ in 0 ..< 100 {
            await Task.yield()
        }
    }

    private func assertRefused(_ operation: () async throws -> Void, file: StaticString = #filePath, line: UInt = #line) async {
        await assertThrowsErrorAsync(operation, verify: { error in
            XCTAssertTrue(error is HistoryStorage.Unavailable, "\(error)", file: file, line: line)
        }, file: file, line: line)
    }

    func testResetWaitsForADelayedScanRefusesNewReadersAndDiscardsItsResult() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        try fixture.insertSplatoon2Record(session: "from the old store")
        let history = makeHistory(fixture)
        let tuberose = makeTuberose(fixture, over: history)
        let gate = MainActorGate()
        let scan = tuberose.scanTokens
        tuberose.scanTokens = { [events] container, since, paths, excluded, lockURL in
            // Only the first is delayed, so that one admitted by mistake fails the test instead of hanging it.
            let isFirst = await MainActor.run {
                events.scans += 1
                return events.scans == 1
            }
            if isFirst { await gate.wait() }
            let results = try await scan(container, since, paths, excluded, lockURL)
            await MainActor.run { events.all.append("scan finished: \(results.filter { $0.match != nil }.count) token") }
            return results
        }

        let refresh = Task { try await tuberose.refreshTokensFromRecords() }
        await gate.entered()
        history.simulateStoreFailure()
        let reset = Task { await history.reset() }
        await settle()

        XCTAssertEqual(events.all, ["tunnel stopped"], "The reset is past the tunnel and waits for the scan")
        XCTAssertEqual(history.state, .resetting)
        await assertRefused { try await history.withHistoryContainer { _, _ in XCTFail("A new reader was admitted") } }
        await assertRefused { try await tuberose.refreshTokensFromRecords() }
        await assertRefused { try await tuberose.refreshTokensFromRecords(in: fixture.context) }
        await assertRefused { try await tuberose.setToken(recordID: UUID().uuidString) }
        await assertThrowsErrorAsync { try await tuberose.clearAllHistory(in: fixture.context) } verify: { error in
            XCTAssertTrue(error is HistoryStorage.Unavailable, "\(error)")
        }

        gate.open()
        try await refresh.value
        let result = await reset.value

        XCTAssertEqual(result, .completed)
        XCTAssertEqual(events.all, ["tunnel stopped", "scan finished: 1 token", "reset"])
        XCTAssertEqual(fixture.storage.writeCount, 0, "A token of the old store is not saved")
        XCTAssertTrue(tuberose.tokens.isEmpty)
        XCTAssertTrue(tuberose.lastProcessedRecordDate.isEmpty)
    }

    func testResultsOfAPreviousGenerationDoNotOverwriteTheStateAfterAReset() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let history = makeHistory(fixture)
        let tuberose = makeTuberose(fixture, over: history)
        let token = try TokenFixture.token(host: splatoon, accessToken: "from the old store")
        let results = [TokenRecordScanner.Result(host: splatoon, newest: .now, match: .init(token: token, capturedAt: .now))]
        let previous = try await history.withHistoryContainer { _, generation in generation }

        history.simulateStoreFailure()
        let reset = await history.reset()
        XCTAssertEqual(reset, .completed)
        XCTAssertEqual(history.state, .ready)
        try await tuberose.applyScanResults(results, from: previous)

        XCTAssertEqual(fixture.storage.writeCount, 0)
        XCTAssertTrue(tuberose.tokens.isEmpty)
        XCTAssertTrue(tuberose.lastProcessedRecordDate.isEmpty)

        // The same results of the current store are applied, so only their generation kept them out.
        let current = try await history.withHistoryContainer { _, generation in generation }
        XCTAssertNotEqual(current, previous)
        try await tuberose.applyScanResults(results, from: current)
        XCTAssertEqual(tuberose.tokens, [token])
    }

    func testAFailedResetStillOutdatesEarlierReads() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let history = fixture.makeHistory(reset: { throw ReadFailure() })
        let previous = try await history.withHistoryContainer { _, generation in generation }

        history.simulateStoreFailure()
        let result = await history.reset()

        XCTAssertEqual(result, .failed)
        XCTAssertNotEqual(history.storeGeneration, previous)
        XCTAssertFalse(history.isCurrent(history.storeGeneration), "Nothing is applied while the store is closed")
    }

    func testAReaderThatThrowsDoesNotHoldUpAReset() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let history = makeHistory(fixture)
        await assertThrowsErrorAsync { try await history.withHistoryContainer { _, _ in throw ReadFailure() } }

        history.simulateStoreFailure()
        let reset = Task { await history.reset() }
        await settle()

        XCTAssertEqual(events.all, ["tunnel stopped", "reset"])
        let result = await reset.value
        XCTAssertEqual(result, .completed)
    }

    func testAResetWaitsForEveryReader() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let history = makeHistory(fixture)
        let gates = [MainActorGate(), MainActorGate()]
        var readers: [Task<Void, any Error>] = []
        for gate in gates {
            readers.append(Task { try await history.withHistoryContainer { _, _ in await gate.wait() } })
            await gate.entered()
        }
        history.simulateStoreFailure()
        let reset = Task { await history.reset() }

        gates[0].open()
        await settle()
        XCTAssertEqual(events.all, ["tunnel stopped"], "One reader is left")

        gates[1].open()
        let result = await reset.value
        XCTAssertEqual(result, .completed)
        XCTAssertEqual(events.all, ["tunnel stopped", "reset"])
        for reader in readers {
            try await reader.value
        }
    }
}
