//
//  HTTPPluginTransportConsentTests+Revocation.swift
//  InterceptorTests
//
//  A revision revoked, or a processor shut down, between the last asynchronous authorization and the write: through the
//  real processor, dispatchers and TLS transport, not one application byte reaches the origin.
//

import AutomationCore
import AutomationRepository
import AutomationRuntime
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
                revocationStamp: { pending.permitStamp },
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

    /// The grant change is durable, and the app has neither its receipt nor a refreshed catalog, so it has recorded
    /// nothing about it yet. A send or fetch waiting to be written must be refused all the same.
    func testAPublishedGrantChangeKeepsASendAndAFetchFromBeingWrittenBeforeItsReceipt() async throws {
        for operation in Hook.allCases {
            for change in GrantChange.allCases {
                try await published(change, during: operation)
            }
        }
    }

    /// The permit is taken after the app began to publish and while the grants on disk are still the old ones.
    func testAPermitTakenBetweenTheFirstStampAndThePublicationKeepsASendAndAFetchFromBeingWritten() async throws {
        for operation in Hook.allCases {
            for change in GrantChange.allCases {
                try await published(change, during: operation, isPermitTakenDuringPublication: true)
            }
        }
    }

    private enum GrantChange: CaseIterable { case deactivation, deletion, replacement }

    private func published(_ change: GrantChange, during operation: Hook,
                           isPermitTakenDuringPublication: Bool = false) async throws
    {
        let label = "\(operation) \(change)"
        let directory = URL.temporaryDirectory.appending(path: "TransportPublication-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let suite = "InterceptorTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: directory)
            UserDefaults().removePersistentDomain(forName: suite)
        }
        let catalogURL = directory.appending(path: "catalog.json"), activationURL = directory.appending(path: "active.json")
        let now = AutomationFixtures.now, id = UUID()
        let package = try OutboundAppFixtures.package(id: id, callback: operation.callback)
        let next = try OutboundAppFixtures.package(id: id, callback: operation.callback + "/* next */")
        let catalog = AutomationStore(fileURL: catalogURL)
        let coordinator = InstallationCoordinator(catalogURL: catalogURL, activationURL: activationURL)
        let state = try await installed(package, in: catalog, coordinator)
        let revisionID = try XCTUnwrap(state.installed.first).id
        let second = try AutomationFixtures.snapshot(packages: [next], sequence: 2)
        // Not `refresh`: on the concrete store that resolves to the protocol's throwing default.
        let record = try await catalog.accept(second, acknowledgeUnverified: true, now: now)
        let update = InstallationRequest(package: next, snapshot: second, expectedSourceGeneration: record.generation,
                                         operation: .add)
        let pending = PendingRevocationStore(fileURL: directory.appending(path: "pending.json"), defaults: defaults)
        let holding = PublicationHold(base: coordinator, isHeldBeforePublishing: isPermitTakenDuringPublication)
        let controller = await AutomationController(
            store: catalog, client: FakeRepositoryClient(snapshot: second, packages: [next]), executor: FakeScriptRunner(),
            clock: { now }, installationCoordinator: holding, pendingRevocationStore: pending,
            hasCaptureConsent: { true }, stopCapture: {},
        )
        await controller.load()
        let store = PluginActivationStore(fileURL: activationURL, catalogURL: catalogURL)
        let snapshot = try await store.snapshot()
        let pause = LoopPause()
        let sends = OSAllocatedUnfairLock(initialState: [HTTPPluginOutboundOutcome]())
        let fetches = FetchCompletions()
        let finished = XCTestExpectation(description: "operation ended")

        let bytes = try await received(host: "secondary.example.com") { transport in
            let processor = HTTPPluginProcessor(
                store: store, snapshot: snapshot,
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
                    if operation == .fetch {
                        finished.fulfill()
                    }
                },
                // A revocation is listed from its start, which alone would refuse. Left out, so that the stamps have to.
                isRevocationPending: { change != .deactivation && pending.blocks($0) },
                revocationStamp: { pending.permitStamp },
            )
            defer { processor.shutdown() }
            let request = HTTPPluginRequest(id: UUID(), method: "GET", host: "api.example.com", path: "/credentials",
                                            headers: [:], body: Data())
            let response = HTTPPluginResponse(status: 200, headers: [:], body: Data(#"{"accessToken":"token"}"#.utf8))
            if !isPermitTakenDuringPublication {
                _ = try await processor.process(.responseLeave, request: request, response: response)
                await fulfillment(of: [pause.reached], timeout: 5)
            }
            let recorded = pending.recordStamp
            let approval = InstallationApproval(packageBytes: next.bytes, expectedGrantGeneration: snapshot.generation)
            let selectionGeneration = state.selectionGeneration
            let mutation = Task { @MainActor in
                await apply(change, to: revisionID, of: controller, offering: update,
                            selectionGeneration: selectionGeneration, approval: approval)
            }
            if isPermitTakenDuringPublication {
                await fulfillment(of: [holding.publishing], timeout: 5)
                let unpublished = try await store.snapshot()
                XCTAssertTrue(unpublished.contains(revisionID: revisionID), label)
                _ = try await processor.process(.responseLeave, request: request, response: response)
                await fulfillment(of: [pause.reached], timeout: 5)
                holding.publish()
            }
            await fulfillment(of: [holding.published], timeout: 5)
            XCTAssertTrue(pending.isGrantPublicationInProgress, label)
            let published = try await store.snapshot()
            XCTAssertFalse(published.contains(revisionID: revisionID), label)
            XCTAssertEqual(pending.blocks(revisionID), change == .deactivation, "\(label): only a revocation is listed")
            XCTAssertEqual(pending.recordStamp != recorded, change == .deactivation, "\(label): and calls Auto Connect off")
            pause.release()
            await fulfillment(of: [finished], timeout: 5)
            holding.release()
            await mutation.value
        }
        XCTAssertFalse(pending.isGrantPublicationInProgress, label)
        XCTAssertFalse(pending.blocks(revisionID), "\(label): nothing is left pending")
        XCTAssertEqual(bytes, 0, label)
        XCTAssertEqual(sends.withLock { $0 }, operation == .send ? [.rejected] : [], label)
        XCTAssertEqual(fetches.values, operation == .fetch ? [.failed] : [], label)
    }

    @MainActor
    private func apply(_ change: GrantChange, to revisionID: String, of controller: AutomationController,
                       offering update: InstallationRequest, selectionGeneration: UUID, approval: InstallationApproval) async
    {
        switch change {
            case .deactivation: await controller.revokeActivation(id: revisionID)
            case .deletion: await controller.deleteScript(id: revisionID)
            case .replacement:
                _ = try? await controller.commitInstallationUpdate(
                    update, baseRevisionID: revisionID,
                    expectedSelectionGeneration: selectionGeneration, approval: approval,
                )
        }
    }
}

extension HTTPPluginTransportConsentTests {
    /// `package` installed from a verified repository and granted.
    private func installed(_ package: PluginPackage, in catalog: AutomationStore, _ coordinator: InstallationCoordinator)
        async throws -> InstallationState
    {
        let snapshot = try AutomationFixtures.snapshot(packages: [package])
        let record = try await catalog.accept(snapshot, acknowledgeUnverified: true, now: AutomationFixtures.now)
        let state = try coordinator.batch(
            [InstallationRequest(package: package, snapshot: snapshot, expectedSourceGeneration: record.generation,
                                 operation: .add)],
            expectedSelectionGeneration: coordinator.state().selectionGeneration, now: AutomationFixtures.now,
        )
        let revisionID = try XCTUnwrap(state.installed.first).id
        return try coordinator.activate(
            revisionID: revisionID, expectedSelectionGeneration: state.selectionGeneration,
            approval: InstallationApproval(packageBytes: package.bytes, expectedGrantGeneration: state.activation.generation),
            captureConsent: { true },
        )
    }
}

/// Holds a grant change after its durable publication and before the app has the receipt, and if asked, before the
/// publication as well.
private final class PublicationHold: InstallationCoordinating {
    let publishing = XCTestExpectation(description: "about to publish")
    let published = XCTestExpectation(description: "published")
    private let base: InstallationCoordinator
    private let isHeldBeforePublishing: Bool
    private let proceeding = DispatchSemaphore(value: 0)
    private let resumed = DispatchSemaphore(value: 0)

    init(base: InstallationCoordinator, isHeldBeforePublishing: Bool) {
        self.base = base
        self.isHeldBeforePublishing = isHeldBeforePublishing
    }

    func publish() {
        proceeding.signal()
    }

    private func holdBeforePublishing() {
        guard isHeldBeforePublishing else { return }
        publishing.fulfill()
        _ = proceeding.wait(timeout: .now() + 10)
    }

    func release() {
        resumed.signal()
    }

    /// Called on the worker of the mutation, so blocking it keeps the app from going on. Bounded, so a failure cannot hang.
    private func hold(_ state: InstallationState) -> InstallationState {
        published.fulfill()
        _ = resumed.wait(timeout: .now() + 10)
        return state
    }

    func state() throws -> InstallationState {
        try base.state()
    }

    func batch(_ requests: [InstallationRequest], expectedSelectionGeneration: UUID, now: Date) throws -> InstallationState {
        try base.batch(requests, expectedSelectionGeneration: expectedSelectionGeneration, now: now)
    }

    func importLocal(_ bytes: Data, operation: InstallationOperation, expectedSelectionGeneration: UUID) throws -> InstallationState {
        try base.importLocal(bytes, operation: operation, expectedSelectionGeneration: expectedSelectionGeneration)
    }

    func activate(revisionID: String, expectedSelectionGeneration: UUID, approval: InstallationApproval,
                  captureConsent: @Sendable () -> Bool) throws -> InstallationState
    {
        try base.activate(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration,
                          approval: approval, captureConsent: captureConsent)
    }

    func deactivate(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        holdBeforePublishing()
        return try hold(base.deactivate(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration))
    }

    func delete(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        holdBeforePublishing()
        return try hold(base.delete(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration))
    }

    func update(_ request: InstallationRequest, baseRevisionID: String, expectedSelectionGeneration: UUID,
                approval: InstallationApproval?, now: Date, captureConsent: @Sendable () -> Bool) throws -> InstallationState
    {
        holdBeforePublishing()
        return try hold(base.update(request, baseRevisionID: baseRevisionID, expectedSelectionGeneration: expectedSelectionGeneration,
                                    approval: approval, now: now, captureConsent: captureConsent))
    }
}
