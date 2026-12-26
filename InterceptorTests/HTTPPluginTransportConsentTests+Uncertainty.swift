//
//  HTTPPluginTransportConsentTests+Uncertainty.swift
//  InterceptorTests
//
//  A pending list that cannot be read once discards what was admitted before, and only that: the revision is not taken
//  for revoked, so later work runs again on the same connection and grants.
//

import AutomationCore
@testable import Interceptor
import MudmouthHTTPHooks
import NIOPosix
import os
import XCTest

extension HTTPPluginTransportConsentTests {
    /// Answers one read with what it was told, and `.allowed` otherwise.
    private final class ScriptedStatus: Sendable {
        private let next = OSAllocatedUnfairLock(initialState: PendingRevocationStatus.allowed)

        func answerOnce(_ status: PendingRevocationStatus) {
            next.withLock { $0 = status }
        }

        func read() -> PendingRevocationStatus {
            next.withLock { status in
                defer { status = .allowed }
                return status
            }
        }
    }

    private struct Granted {
        let directory: URL
        let defaults: UserDefaults
        let store: PluginActivationStore
        let snapshot: PluginActivationSnapshot
        let revisionID: String
    }

    private func granted(callback: String) async throws -> Granted {
        let directory = URL.temporaryDirectory.appending(path: "Uncertainty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "InterceptorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let package = try OutboundAppFixtures.package(callback: callback)
        let (store, revisions) = try await AutomationFixtures.activationContext(packages: [package],
                                                                                activationURL: directory.appending(path: "active.json"))
        let revisionID = try XCTUnwrap(revisions.first).id
        let empty = try await store.snapshot()
        let snapshot = try await store.activate(package, revisionID: revisionID, expectedGeneration: empty.generation)
        return Granted(directory: directory, defaults: defaults, store: store, snapshot: snapshot, revisionID: revisionID)
    }

    private var credentials: HTTPPluginRequest {
        HTTPPluginRequest(id: UUID(), method: "GET", host: "api.example.com", path: "/credentials", headers: [:], body: Data())
    }

    private var token: HTTPPluginResponse {
        HTTPPluginResponse(status: 200, headers: [:], body: Data(#"{"accessToken":"token"}"#.utf8))
    }

    private func assertDiscarded(_ result: HTTPPluginEnterResult, _ label: String) async {
        XCTAssertFalse(result.isStillValid?() ?? true, label)
        let isAuthorized = await result.isAuthorized?()
        XCTAssertEqual(isAuthorized, false, label)
    }

    private func assertUsable(_ result: HTTPPluginEnterResult, _ label: String) async {
        XCTAssertTrue(result.isStillValid?() ?? false, label)
        let isAuthorized = await result.isAuthorized?()
        XCTAssertEqual(isAuthorized, true, label)
    }

    func testAListUnreadableOnceDiscardsWhatWasAdmittedAndNothingAfter() async throws {
        let granted = try await granted(callback: "Interceptor.send('profile',{headers:{authorization:'Bearer token'}});")
        let status = ScriptedStatus()
        let sent = XCTestExpectation(description: "sent")
        let transport = OutboundRecordingTransport()
        let processor = HTTPPluginProcessor(
            store: granted.store, snapshot: granted.snapshot, hasCaptureConsent: { true }, outboundTransport: transport,
            outboundObserver: { _, _ in sent.fulfill() }, revocationStatus: { _ in status.read() },
        )
        defer { processor.shutdown() }
        func enter() async throws -> HTTPPluginEnterResult {
            try await processor.processEnter(.responseLeave, request: credentials, response: token)
        }

        // Found out by another phase, and by the recheck of the held result itself.
        for isFoundByAPhase in [true, false] {
            let label = isFoundByAPhase ? "found by a phase" : "found by a recheck"
            let held = try await enter()
            await assertUsable(held, label)
            status.answerOnce(.temporarilyUnavailable)
            if isFoundByAPhase {
                do {
                    _ = try await enter()
                    XCTFail("the phase that could not read the list must be refused")
                } catch { XCTAssertEqual(error as? HTTPPluginProcessor.Failure, .revoked) }
            } else {
                let isAuthorized = await held.isAuthorized?()
                XCTAssertEqual(isAuthorized, false, label)
            }
            // The list reads again, and the grants are the ones the connection was admitted with.
            await assertDiscarded(held, label)
            held.onAccept?()
        }

        let fresh = try await enter()
        await assertUsable(fresh, "fresh")
        fresh.onAccept?()
        await fulfillment(of: [sent], timeout: 5)
        XCTAssertEqual(transport.requests.count, 1, "nothing held back was sent")
        let current = try await granted.store.snapshot()
        XCTAssertEqual(current, granted.snapshot)

        // A listed revision stays refused, although the list no longer names it.
        status.answerOnce(.confirmedRevoked)
        let skipped = try await enter()
        XCTAssertNil(skipped.onAccept)
        let after = try await enter()
        XCTAssertFalse(after.isStillValid?() ?? true)
    }

    /// Runs one operation and holds it where its bytes leave. When `isInterrupted`, the list is unreadable for one phase
    /// meanwhile, and another operation follows. Returns how the operations ended and what reached the origin.
    private func held(callback: String, isInterrupted: Bool) async throws -> (ends: [String], bytes: Int) {
        let granted = try await granted(callback: callback)
        let list = granted.directory.appending(path: "pending.json")
        let pending = PendingRevocationStore(fileURL: list, defaults: granted.defaults)
        let pause = LoopPause()
        let ends = OSAllocatedUnfairLock(initialState: [String]())
        func ended(after count: Int) async throws {
            for _ in 0 ..< 500 where ends.withLock({ $0.count }) <= count {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertGreaterThan(ends.withLock { $0.count }, count, callback)
        }

        let bytes = try await received(host: "secondary.example.com") { transport in
            let processor = HTTPPluginProcessor(
                store: granted.store, snapshot: granted.snapshot,
                hasCaptureConsent: {
                    if MultiThreadedEventLoopGroup.currentEventLoop != nil {
                        pause.hold()
                    }
                    return true
                },
                outboundTransport: transport,
                outboundObserver: { _, outcome in ends.withLock { $0.append("\(outcome)") } },
                fetchObserver: { completion in ends.withLock { $0.append("\(completion)") } },
                revocationStatus: { pending.status(for: $0) },
                revocationStamp: { pending.permitStamp },
            )
            defer { processor.shutdown() }
            _ = try await processor.process(.responseLeave, request: credentials, response: token)
            await fulfillment(of: [pause.reached], timeout: 5)
            if isInterrupted {
                try Data("{".utf8).write(to: list)
                XCTAssertEqual(pending.status(for: granted.revisionID), .temporarilyUnavailable)
                do {
                    _ = try await processor.process(.responseLeave, request: credentials, response: token)
                    XCTFail("the phase that could not read the list must be refused")
                } catch { XCTAssertEqual(error as? HTTPPluginProcessor.Failure, .revoked) }
                try FileManager.default.removeItem(at: list)
            }
            pause.release()
            try await ended(after: 0)
            guard isInterrupted else { return }
            // A fetch run frees its slot just after it reports, so an immediate next one can find it taken.
            repeat {
                let count = ends.withLock { $0.count }
                _ = try await processor.process(.responseLeave, request: credentials, response: token)
                try await ended(after: count)
            } while ends.withLock { $0.last } == "rejected" && ends.withLock { $0.count } < 20
        }
        return (ends.withLock { $0 }, bytes)
    }

    func testAnUnreadableListKeepsTheHeldSendFromBeingWrittenAndNotTheNextOne() async throws {
        let send = "Interceptor.send('profile',{headers:{authorization:'Bearer token'}});"
        let alone = try await held(callback: send, isInterrupted: false)
        let interrupted = try await held(callback: send, isInterrupted: true)
        XCTAssertEqual(interrupted.ends, ["rejected", "response(200)"])
        XCTAssertGreaterThan(alone.bytes, 0)
        XCTAssertEqual(interrupted.bytes, alone.bytes, "only the later send was written")
    }

    func testAnUnreadableListKeepsTheHeldFetchFromBeingWrittenAndNotTheNextOne() async throws {
        let fetch = "return (async()=>{await fetch('https://secondary.example.com/profile');})();"
        let alone = try await held(callback: fetch, isInterrupted: false)
        let interrupted = try await held(callback: fetch, isInterrupted: true)
        XCTAssertEqual(interrupted.ends.first, "failed")
        XCTAssertEqual(interrupted.ends.last, "completed")
        XCTAssertGreaterThan(alone.bytes, 0)
        XCTAssertEqual(interrupted.bytes, alone.bytes, "only the later fetch was written")
    }

    func testTheStatusTellsAListedRevocationFromAListThatCannotBeRead() async throws {
        let granted = try await granted(callback: "")
        let list = granted.directory.appending(path: "pending.json")
        let pending = PendingRevocationStore(fileURL: list, defaults: granted.defaults)
        func assertStatus(_ status: PendingRevocationStatus, _ id: String = "other", line: UInt = #line) {
            XCTAssertEqual(pending.status(for: id), status, line: line)
            XCTAssertEqual(pending.blocks(id), status != .allowed, line: line)
        }

        assertStatus(.allowed)
        try pending.insert("listed")
        assertStatus(.confirmedRevoked, "listed")
        assertStatus(.allowed)
        granted.defaults.set(true, forKey: PendingRevocationStore.writeFailedKey)
        assertStatus(.temporarilyUnavailable, "listed")
        assertStatus(.temporarilyUnavailable)
        pending.clearWriteFailure()
        assertStatus(.confirmedRevoked, "listed")
        try Data("{".utf8).write(to: list)
        assertStatus(.temporarilyUnavailable, "listed")
        let unreachable = PendingRevocationStore(resolvingFileURL: { nil }, defaults: granted.defaults)
        XCTAssertEqual(unreachable.status(for: "listed"), .temporarilyUnavailable)
    }
}
