//
//  HistoryOpeningTests.swift
//  InterceptorTests
//
//  The first open of the history runs off the main actor, and what needs the store at launch waits for it.
//

@testable import Interceptor
@testable import Mudmouth
import SwiftData
import XCTest

@MainActor
final class HistoryOpeningTests: XCTestCase {
    private struct OpenFailure: Error {}

    /// A history whose open blocks its thread until `release` is signalled, as a long migration does.
    private func makeSlowStorage(
        _ container: ModelContainer, fails: Bool = false,
    ) -> (storage: HistoryStorage, entered: XCTestExpectation, release: DispatchSemaphore) {
        let entered = expectation(description: "The store is being opened")
        let release = DispatchSemaphore(value: 0)
        let storage = HistoryStorage(
            open: {
                XCTAssertFalse(Thread.isMainThread)
                entered.fulfill()
                // Only times out when the open holds up the test that would signal it.
                XCTAssertEqual(release.wait(timeout: .now() + 10), .success)
                if fails { throw OpenFailure() }
                return container
            },
            reset: { _ in XCTFail("Nothing may be erased while the store is being opened") },
            stopCapture: { XCTFail("Capture is left alone") },
            checkVPNStatus: { .status(.disconnected) },
        )
        return (storage, entered, release)
    }

    private func assertOpening(_ storage: HistoryStorage, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(storage.state, .opening, file: file, line: line)
        XCTAssertNil(storage.container, file: file, line: line)
        XCTAssertFalse(storage.canRetry, file: file, line: line)
        XCTAssertFalse(storage.canReset, file: file, line: line)
    }

    func testTheFirstOpenRunsOffTheMainActorAndPublishesTheStore() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let (storage, entered, release) = makeSlowStorage(fixture.container)
        assertOpening(storage)

        await fulfillment(of: [entered], timeout: 5)
        // Running here while the open is blocked is the main actor being free.
        assertOpening(storage)
        release.signal()
        await storage.waitForOpen()

        XCTAssertEqual(storage.state, .ready)
        XCTAssertTrue(storage.container === fixture.container)
        XCTAssertNil(storage.failure)
    }

    func testAFailedFirstOpenLeadsToRecovery() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let (storage, entered, release) = makeSlowStorage(fixture.container, fails: true)

        await fulfillment(of: [entered], timeout: 5)
        assertOpening(storage)
        release.signal()
        await storage.waitForOpen()

        XCTAssertEqual(storage.state, .failed)
        XCTAssertNil(storage.container)
        XCTAssertNotNil(storage.failure)
        XCTAssertTrue(storage.canRetry)
        XCTAssertTrue(storage.canReset)
    }

    func testRetryAndResetAreRefusedWhileOpening() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let (storage, entered, release) = makeSlowStorage(fixture.container)
        await fulfillment(of: [entered], timeout: 5)

        storage.retry()
        let result = await storage.reset()

        XCTAssertEqual(result, .refused)
        assertOpening(storage)
        release.signal()
        await storage.waitForOpen()
        XCTAssertEqual(storage.state, .ready)
        XCTAssertEqual(storage.storeGeneration, 0)
    }

    /// The first activation and a tapped notification arrive while a large store is still being migrated.
    func testReadersAndAutoConnectAtLaunchWaitForTheFirstOpen() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let (storage, entered, release) = makeSlowStorage(fixture.container)
        let tuberose = Tuberose(
            store: SSLProxyingListStore(defaults: fixture.preferences), storage: fixture.storage,
            consentStore: fixture.consentStore, preferences: fixture.preferences,
            pendingRevocations: fixture.pendingRevocations, diagnostics: fixture.diagnostics, vpn: fixture.vpn.source,
            connect: { if $0?() != false { fixture.vpn.connect() } },
            isStorageRecoveryActive: { storage.state != .ready }, historyStorage: { storage },
            captureFailures: fixture.failures.source, tokenDeletionJournal: fixture.tokenDeletionJournal, observeLifecycle: false,
        )
        tuberose.activateOnForeground = true
        await fulfillment(of: [entered], timeout: 5)
        var reads = 0

        let reader = Task { try await storage.withHistoryContainer { _, _ in reads += 1 } }
        let connecting = Task { await tuberose.autoConnect() }
        for _ in 0 ..< 100 {
            await Task.yield()
        }
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(fixture.vpn.connects, 0)

        release.signal()
        try await reader.value
        await connecting.value

        XCTAssertEqual(reads, 1)
        XCTAssertEqual(fixture.vpn.connects, 1)
    }
}
