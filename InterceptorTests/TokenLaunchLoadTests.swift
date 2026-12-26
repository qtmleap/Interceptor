//
//  TokenLaunchLoadTests.swift
//  InterceptorTests
//
//  The stored tokens are read off the main actor at launch, and what went stale meanwhile is not shown.
//

@testable import Interceptor
@testable import Mudmouth
import os
import XCTest

@MainActor
final class TokenLaunchLoadTests: XCTestCase {
    private let splatoon2 = "app.splatoon2.nintendo.net"
    private let splatoon3 = "api.lp1.av5ja.srv.nintendo.net"
    private let smash = "app.smashbros.nintendo.net"

    /// Holds the first read of the Splatoon 2 token, after what it returns is settled, until the semaphore is signalled.
    /// The hosts before it have been read by then.
    private func holdRead(of fixture: TuberoseFixture) -> (entered: XCTestExpectation, release: DispatchSemaphore) {
        let entered = expectation(description: "The stored tokens are being read")
        let release = DispatchSemaphore(value: 0)
        let isFirst = OSAllocatedUnfairLock(initialState: true)
        let held = splatoon2
        fixture.storage.onRead = { host in
            guard host == held, isFirst.withLock({ first in defer { first = false }; return first }) else { return }
            entered.fulfill()
            // Bounded, so that a read on the main thread fails the test rather than hang it.
            _ = release.wait(timeout: .now() + 5)
        }
        return (entered, release)
    }

    func testInitReturnsBeforeTheKeychainIsReadAndShowsWhatItHoldsLater() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let stored = try TokenFixture.token(host: splatoon2)
        fixture.storage.local[splatoon2] = stored
        fixture.storage.readErrorHosts = [smash]
        let read = holdRead(of: fixture)

        let tuberose = fixture.makeTuberose()

        XCTAssertEqual(fixture.storage.readCount, 0)
        XCTAssertTrue(tuberose.tokens.isEmpty)
        await fulfillment(of: [read.entered], timeout: 5)
        XCTAssertTrue(tuberose.tokens.isEmpty)

        read.release.signal()
        await tuberose.storedTokenLoad?.value

        XCTAssertEqual(tuberose.tokens, [stored])
        XCTAssertEqual(tuberose.tokenRefreshError, TokenStorageUnreadable().localizedDescription)
        XCTAssertEqual(fixture.storage.mainThreadAccessCount, 0)
    }

    func testAReadThatOutlivesConsentIsDiscarded() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2)
        fixture.storage.legacy[splatoon3] = try TokenFixture.token(host: splatoon3)
        fixture.storage.readErrorHosts = [smash]
        let read = holdRead(of: fixture)
        let tuberose = fixture.makeTuberose()
        await fulfillment(of: [read.entered], timeout: 5)

        tuberose.revokeCaptureConsent()
        read.release.signal()
        await tuberose.storedTokenLoad?.value

        XCTAssertTrue(tuberose.tokens.isEmpty)
        XCTAssertNil(tuberose.tokenRefreshError)
        XCTAssertEqual(fixture.storage.writeCount, 0, "Nothing is migrated once consent is withdrawn")
    }

    func testAReadUnderWayAcrossADeletionDoesNotRestoreTheDeletedTokens() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        let kept = try TokenFixture.token(host: smash)
        fixture.storage.local = try [splatoon2: TokenFixture.token(host: splatoon2), smash: kept]
        fixture.storage.legacy[splatoon3] = try TokenFixture.token(host: splatoon3)
        let read = holdRead(of: fixture)
        let tuberose = fixture.makeTuberose()
        await fulfillment(of: [read.entered], timeout: 5)

        let deletion = Task {
            try await tuberose.deleteToken(forHost: splatoon2)
            try await tuberose.deleteToken(forHost: splatoon3)
        }
        let requested = await waitUntil { tuberose.tokenDeletionGeneration > 0 }
        XCTAssertTrue(requested)
        read.release.signal()
        try await deletion.value
        await tuberose.storedTokenLoad?.value

        XCTAssertEqual(tuberose.tokens, [kept], "The others are still shown")
        XCTAssertEqual(fixture.storage.local, [smash: kept])
        XCTAssertEqual(fixture.storage.writeCount, 0, "The synced copy of a deleted token is not migrated")
    }

    func testAnEarlierReadIsNotShownOverALaterLoad() async throws {
        let fixture = try TuberoseFixture(testCase: self)
        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "earlier")
        let read = holdRead(of: fixture)
        let tuberose = fixture.makeTuberose()
        await fulfillment(of: [read.entered], timeout: 5)

        fixture.storage.local[splatoon2] = try TokenFixture.token(host: splatoon2, accessToken: "later")
        let loads = tuberose.tokenLoadGeneration
        let later = Task { try await tuberose.loadStoredTokens() }
        let requested = await waitUntil { tuberose.tokenLoadGeneration > loads }
        XCTAssertTrue(requested)
        read.release.signal()
        try await later.value
        await tuberose.storedTokenLoad?.value

        XCTAssertEqual(tuberose.tokens.map(\.accessToken), ["later"])
    }
}
