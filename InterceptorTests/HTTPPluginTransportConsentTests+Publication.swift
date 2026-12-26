//
//  HTTPPluginTransportConsentTests+Publication.swift
//  InterceptorTests
//
//  Between the two stamps of a grant publication the grants read may still be the old ones: a permit taken there, through
//  the real processor, dispatchers and TLS transport, writes not one application byte.
//

import AutomationCore
@testable import Interceptor
import MudmouthHTTPHooks
import os
import XCTest

extension HTTPPluginTransportConsentTests {
    private enum Operation: CaseIterable {
        case send, fetch

        var callback: String {
            switch self {
                case .send: "Interceptor.send('profile',{headers:{authorization:'Bearer token'}});"
                case .fetch: "return (async()=>{await fetch('https://secondary.example.com/profile');})();"
            }
        }
    }

    private enum Publications: CaseIterable {
        /// Begun, and the grants not yet published.
        case underWay
        /// Of two that overlap, only one has ended.
        case firstOfTwoEnded, secondOfTwoEnded
        case ended, bothEnded
        /// Never ended, as after a crash.
        case leaseExpired

        var isBlocking: Bool {
            self == .underWay || self == .firstOfTwoEnded || self == .secondOfTwoEnded
        }

        func apply(to pending: PendingRevocationStore, clock: LiveLocked<Date>) {
            let first = pending.beginGrantPublication()
            switch self {
                case .underWay: break
                case .ended: pending.endGrantPublication(first)
                case .leaseExpired: clock.value += PendingRevocationStore.publicationLease + 1
                case .firstOfTwoEnded, .secondOfTwoEnded, .bothEnded:
                    let second = pending.beginGrantPublication()
                    if self != .secondOfTwoEnded {
                        pending.endGrantPublication(first)
                    }
                    if self != .firstOfTwoEnded {
                        pending.endGrantPublication(second)
                    }
            }
        }
    }

    /// Runs one `operation` of a plugin whose permit is taken after `publications`.
    private func written(_ operation: Operation, after publications: Publications) async throws {
        let label = "\(operation) \(publications)"
        let directory = URL.temporaryDirectory.appending(path: "GrantPublication-\(UUID().uuidString)")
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
        let snapshot = try await store.activate(package, revisionID: XCTUnwrap(revisions.first).id,
                                                expectedGeneration: empty.generation)
        let clock = LiveLocked(Date())
        let pending = PendingRevocationStore(fileURL: directory.appending(path: "pending.json"), defaults: defaults,
                                             now: { clock.value })
        let sends = OSAllocatedUnfairLock(initialState: [HTTPPluginOutboundOutcome]())
        let fetches = FetchCompletions()
        let finished = XCTestExpectation(description: "operation ended")

        let bytes = try await received(host: "secondary.example.com") { transport in
            let processor = HTTPPluginProcessor(
                store: store, snapshot: snapshot, hasCaptureConsent: { true }, outboundTransport: transport,
                outboundObserver: { _, outcome in
                    sends.withLock { $0.append(outcome) }
                    finished.fulfill()
                },
                fetchObserver: {
                    fetches.append($0)
                    if operation == .fetch {
                        finished.fulfill()
                    }
                },
                isRevocationPending: { pending.blocks($0) },
                revocationStamp: { pending.permitStamp },
            )
            defer { processor.shutdown() }
            publications.apply(to: pending, clock: clock)
            XCTAssertEqual(pending.isGrantPublicationInProgress, publications.isBlocking, label)
            XCTAssertEqual(pending.permitStamp == nil, publications.isBlocking, label)
            let request = HTTPPluginRequest(id: UUID(), method: "GET", host: "api.example.com", path: "/credentials",
                                            headers: [:], body: Data())
            let response = HTTPPluginResponse(status: 200, headers: [:], body: Data(#"{"accessToken":"token"}"#.utf8))
            _ = try await processor.process(.responseLeave, request: request, response: response)
            await fulfillment(of: [finished], timeout: 5)
        }
        if publications.isBlocking {
            XCTAssertEqual(bytes, 0, label)
            XCTAssertEqual(sends.withLock { $0 }, operation == .send ? [.rejected] : [], label)
            XCTAssertEqual(fetches.values, operation == .fetch ? [.failed] : [], label)
        } else {
            XCTAssertGreaterThan(bytes, 0, label)
            XCTAssertEqual(sends.withLock { $0 }, operation == .send ? [.response(200)] : [], label)
            XCTAssertEqual(fetches.values, operation == .fetch ? [.completed] : [], label)
        }
    }

    func testAPermitTakenWhileGrantsArePublishedWritesNothing() async throws {
        for operation in Operation.allCases {
            for publications in Publications.allCases where publications.isBlocking {
                try await written(operation, after: publications)
            }
        }
    }

    func testPermitsOpenAgainOnceEveryPublicationEndedOrLapsed() async throws {
        for operation in Operation.allCases {
            for publications in Publications.allCases where !publications.isBlocking {
                try await written(operation, after: publications)
            }
        }
    }
}
