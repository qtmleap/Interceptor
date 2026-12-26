//
//  HTTPPluginTransportConsentTests+Revocation.swift
//  InterceptorTests
//
//  A revision revoked, or a processor shut down, between the last asynchronous authorization and the write: through the
//  real processor, dispatchers and TLS transport, not one application byte reaches the origin.
//

import AutomationCore
@testable import Interceptor
import MudmouthHTTPHooks
import NIOPosix
import os
import XCTest

extension HTTPPluginTransportConsentTests {
    private enum Hook: CaseIterable {
        case send, fetch

        var callback: String {
            switch self {
                case .send: "Interceptor.send('profile',{headers:{authorization:'Bearer token'}});"
                case .fetch: "return (async()=>{await fetch('https://secondary.example.com/profile');})();"
            }
        }
    }

    private enum Interruption: CaseIterable {
        /// The app could not write the revocation, so only the pending list says so.
        case pendingRevocation
        /// The app revoked the grant, which the tunnel has not read yet.
        case deactivation
        case shutdown
    }

    private struct Interrupted {
        var sends: [HTTPPluginOutboundOutcome] = []
        var fetches: [HTTPPluginFetchDispatcher.Completion] = []
        var bytes = 0
    }

    /// Runs one `operation` of a plugin and applies `interruption` while the event loop is about to write it.
    private func interrupted(_ operation: Hook, interruption: Interruption?) async throws -> Interrupted {
        let directory = URL.temporaryDirectory.appending(path: "TransportRevocation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "InterceptorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let package = try OutboundAppFixtures.package(callback: operation.callback)
        let (store, revisions) = try await AutomationFixtures.activationContext(packages: [package],
                                                                                activationURL: directory.appending(path: "active.json"))
        let empty = try await store.snapshot()
        let revisionID = try XCTUnwrap(revisions.first).id
        let snapshot = try await store.activate(package, revisionID: revisionID, expectedGeneration: empty.generation)
        let pending = PendingRevocationStore(fileURL: directory.appending(path: "pending.json"), defaults: defaults)
        let pause = LoopPause()
        let sends = OSAllocatedUnfairLock(initialState: [HTTPPluginOutboundOutcome]())
        let fetches = FetchCompletions()
        let finished = XCTestExpectation(description: "operation ended")

        let bytes = try await received(host: "secondary.example.com") { transport in
            let processor = HTTPPluginProcessor(
                store: store, snapshot: snapshot,
                // Only the transport's last check runs on an event loop.
                hasCaptureConsent: {
                    if MultiThreadedEventLoopGroup.currentEventLoop != nil {
                        pause.hold()
                    }
                    return true
                },
                outboundTransport: transport,
                outboundObserver: { _, outcome in
                    sends.withLock { $0.append(outcome) }
                    finished.fulfill()
                },
                fetchObserver: {
                    fetches.append($0)
                    // A send is queued by a run of its own only when the hook is asynchronous.
                    if operation == .fetch {
                        finished.fulfill()
                    }
                },
                isRevocationPending: { pending.blocks($0) },
                revocationStamp: { pending.recordStamp },
            )
            let request = HTTPPluginRequest(id: UUID(), method: "GET", host: "api.example.com", path: "/credentials",
                                            headers: [:], body: Data())
            let response = HTTPPluginResponse(status: 200, headers: [:], body: Data(#"{"accessToken":"token"}"#.utf8))
            _ = try await processor.process(.responseLeave, request: request, response: response)
            await fulfillment(of: [pause.reached], timeout: 5)
            switch interruption {
                case .pendingRevocation:
                    try pending.insert(revisionID)
                case .deactivation:
                    _ = try await store.revoke(revisionID: revisionID)
                    // As the app does once a revocation was written.
                    try pending.remove(revisionID)
                case .shutdown:
                    processor.shutdown()
                case nil:
                    break
            }
            pause.release()
            await fulfillment(of: [finished], timeout: 5)
            processor.shutdown()
        }
        return Interrupted(sends: sends.withLock { $0 }, fetches: fetches.values, bytes: bytes)
    }

    func testAnUninterruptedSendAndFetchReachTheOrigin() async throws {
        let send = try await interrupted(.send, interruption: nil)
        XCTAssertEqual(send.sends, [.response(200)])
        XCTAssertGreaterThan(send.bytes, 0)

        let fetch = try await interrupted(.fetch, interruption: nil)
        XCTAssertEqual(fetch.fetches, [.completed])
        XCTAssertGreaterThan(fetch.bytes, 0)
    }

    func testARevocationOrShutdownBeforeTheWriteKeepsASendFromBeingWritten() async throws {
        for interruption in Interruption.allCases {
            let result = try await interrupted(.send, interruption: interruption)
            XCTAssertEqual(result.bytes, 0, "\(interruption)")
            XCTAssertEqual(result.sends, [interruption == .shutdown ? .cancelled : .rejected], "\(interruption)")
        }
    }

    func testARevocationOrShutdownBeforeTheWriteKeepsAFetchFromBeingWritten() async throws {
        for interruption in Interruption.allCases {
            let result = try await interrupted(.fetch, interruption: interruption)
            XCTAssertEqual(result.bytes, 0, "\(interruption)")
            XCTAssertEqual(result.fetches, [interruption == .shutdown ? .cancelled : .failed], "\(interruption)")
        }
    }
}
