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
                case .leaseExpired:
                    clock.value += PendingRevocationStore.publicationLease + 1
                    // Closed until the lapse is recorded, which is what the first ask sets off.
                    _ = pending.permitStamp
                    pending.drainLapseMarks()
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

// MARK: - The fence before a commit

extension HTTPPluginTransportConsentTests {
    /// A pending store on a clock the test sets, or makes step past a whole lease on every read.
    private final class Writer: Sendable {
        let time = OSAllocatedUnfairLock(initialState: (now: Date(), step: TimeInterval(0)))
        let directory = URL.temporaryDirectory.appending(path: "GrantFence-\(UUID().uuidString)")
        let suite = "InterceptorTests.\(UUID().uuidString)"
        let package: PluginPackage
        var catalogURL: URL { directory.appending(path: "catalog.json") }
        var activationURL: URL { directory.appending(path: "active.json") }
        var coordinator: InstallationCoordinator {
            InstallationCoordinator(catalogURL: catalogURL, activationURL: activationURL)
        }

        var pending: PendingRevocationStore {
            PendingRevocationStore(
                fileURL: directory.appending(path: "pending.json"), defaults: UserDefaults(suiteName: suite) ?? .standard,
                now: { [time] in time.withLock { $0.now += $0.step; return $0.now } },
            )
        }

        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            package = try OutboundAppFixtures.package()
        }

        func advance(_ seconds: TimeInterval) {
            time.withLock { $0.now += seconds }
        }

        /// Every writer from here on is suspended past its lease between its begin and its commit.
        func suspendWriters(_ isSuspending: Bool = true) {
            time.withLock { $0.step = isSuspending ? PendingRevocationStore.publicationLease + 1 : 0 }
        }

        func bytes() -> Data? {
            try? Data(contentsOf: activationURL)
        }

        func fenced(_ token: UUID) -> InstallationCoordinator {
            coordinator.fenced { [pending] in try pending.verifyGrantPublicationLease(token) }
        }
    }

    private func writer() throws -> Writer {
        let writer = try Writer()
        addTeardownBlock {
            try? FileManager.default.removeItem(at: writer.directory)
            UserDefaults().removePersistentDomain(forName: writer.suite)
        }
        return writer
    }

    private func assertLapsed(_ error: any Error, _ label: String = "") {
        XCTAssertEqual(error as? GrantPublicationError, .leaseExpired, label)
    }

    func testTheFenceRenewsAHeldLeaseAndClosesTheEarlierPermits() throws {
        let writer = try writer()
        let pending = writer.pending
        let token = pending.beginGrantPublication()
        writer.advance(10)
        try pending.verifyGrantPublicationLease(token)
        writer.advance(10)
        XCTAssertTrue(pending.isGrantPublicationInProgress, "renewed for a whole lease")
        writer.advance(PendingRevocationStore.publicationLease)
        XCTAssertNil(pending.permitStamp, "closed until the lapse is recorded")
        pending.drainLapseMarks()
        let lapsed = try XCTUnwrap(pending.permitStamp)
        XCTAssertThrowsError(try pending.verifyGrantPublicationLease(token)) { assertLapsed($0) }
        XCTAssertEqual(pending.permitStamp, lapsed, "a refused writer changes nothing")

        let next = pending.beginGrantPublication()
        let stamp = UserDefaults(suiteName: writer.suite)?.string(forKey: "pendingRevocationGrantStamp")
        try pending.verifyGrantPublicationLease(next)
        XCTAssertNotEqual(UserDefaults(suiteName: writer.suite)?.string(forKey: "pendingRevocationGrantStamp"), stamp)
    }

    func testALeaseWrittenBeforeTheClockWasSetBackIsLapsed() throws {
        let writer = try writer()
        let pending = writer.pending
        let token = pending.beginGrantPublication()
        writer.advance(-86_400)
        XCTAssertNil(pending.permitStamp, "closed until the lapse is recorded")
        pending.drainLapseMarks()
        XCTAssertFalse(pending.isGrantPublicationInProgress, "a crash must not keep the permits closed for a day")
        XCTAssertNotNil(pending.permitStamp)
        XCTAssertThrowsError(try pending.verifyGrantPublicationLease(token)) { assertLapsed($0) }

        let next = pending.beginGrantPublication()
        try pending.verifyGrantPublicationLease(next)
        pending.endGrantPublication(next)
        XCTAssertFalse(pending.isGrantPublicationInProgress)
    }

    func testASuspendedWriterDoesNotCommitAndAnOverlappingOneIsNotDisturbed() throws {
        let writer = try writer()
        let pending = writer.pending, coordinator = writer.coordinator
        let imported = try coordinator.importLocal(writer.package.bytes,
                                                   expectedSelectionGeneration: coordinator.state().selectionGeneration)
        let revisionID = try XCTUnwrap(imported.installed.first).id
        let approval = InstallationApproval(packageBytes: writer.package.bytes,
                                            expectedGrantGeneration: imported.activation.generation)

        // The second begins while the first still holds its lease, which then lapses first.
        let first = pending.beginGrantPublication()
        writer.advance(10)
        let second = pending.beginGrantPublication()
        writer.advance(PendingRevocationStore.publicationLease - 9)
        func leases() -> [String: Double] {
            UserDefaults(suiteName: writer.suite)?.dictionary(forKey: "pendingRevocationGrantPublications")
                as? [String: Double] ?? [:]
        }
        let held = try XCTUnwrap(leases()[second.uuidString])
        var before = writer.bytes()
        XCTAssertThrowsError(try writer.fenced(first).activate(
            revisionID: revisionID, expectedSelectionGeneration: imported.selectionGeneration,
            approval: approval, captureConsent: { true },
        )) { assertLapsed($0) }
        XCTAssertEqual(writer.bytes(), before)
        XCTAssertEqual(leases()[second.uuidString], held, "the refusal leaves the other lease as it was")

        let granted = try writer.fenced(second).activate(
            revisionID: revisionID, expectedSelectionGeneration: imported.selectionGeneration,
            approval: approval, captureConsent: { true },
        )
        XCTAssertTrue(granted.activation.contains(revisionID: revisionID))
        before = writer.bytes()
        XCTAssertThrowsError(try writer.fenced(first).deactivate(
            revisionID: revisionID, expectedSelectionGeneration: granted.selectionGeneration,
        )) { assertLapsed($0) }
        XCTAssertEqual(writer.bytes(), before)

        pending.endGrantPublication(first)
        XCTAssertTrue(pending.isGrantPublicationInProgress, "the other writer still holds its lease")
        try pending.verifyGrantPublicationLease(second)
        pending.endGrantPublication(second)
        XCTAssertFalse(pending.isGrantPublicationInProgress)
    }

    @MainActor
    private func controller(of writer: Writer, coordinated: Bool) async throws -> AutomationController {
        let catalog = AutomationStore(fileURL: writer.catalogURL)
        let snapshot = try AutomationFixtures.snapshot(packages: [writer.package])
        let controller = AutomationController(
            store: catalog, client: FakeRepositoryClient(snapshot: snapshot, packages: [writer.package]),
            executor: FakeScriptRunner(),
            activationStore: PluginActivationStore(fileURL: writer.activationURL, catalogURL: writer.catalogURL),
            installationCoordinator: coordinated ? writer.coordinator : nil, pendingRevocationStore: writer.pending,
            hasCaptureConsent: { true }, stopCapture: {},
        )
        await controller.load()
        return controller
    }

    @MainActor
    func testTheControllerFencesItsGrantsAndRevocations() async throws {
        for coordinated in [true, false] {
            let label = coordinated ? "coordinator" : "grant store"
            let writer = try writer()
            let revision: InstalledRevision
            if coordinated {
                let coordinator = writer.coordinator
                revision = try XCTUnwrap(coordinator.importLocal(
                    writer.package.bytes, expectedSelectionGeneration: coordinator.state().selectionGeneration,
                ).installed.first)
            } else {
                revision = try await AutomationStore(fileURL: writer.catalogURL).importLocal(writer.package.bytes)
            }
            let controller = try await controller(of: writer, coordinated: coordinated)
            let store = PluginActivationStore(fileURL: writer.activationURL, catalogURL: writer.catalogURL)
            let empty = try await store.snapshot()

            writer.suspendWriters()
            var before = writer.bytes()
            await controller.activate(revision, expectedGeneration: empty.generation)
            XCTAssertEqual(controller.activationError as? GrantPublicationError, .leaseExpired, label)
            XCTAssertEqual(controller.activationErrorKey, "AUTO_ERR_SAVE", label)
            XCTAssertEqual(writer.bytes(), before, label)

            writer.suspendWriters(false)
            await controller.activate(revision, expectedGeneration: empty.generation)
            let granted = try await store.snapshot()
            XCTAssertTrue(granted.contains(revisionID: revision.id), label)

            writer.suspendWriters()
            before = writer.bytes()
            let isRevoked = await controller.revokeActivation(id: revision.id)
            XCTAssertFalse(isRevoked, label)
            XCTAssertEqual(writer.bytes(), before, label)
            XCTAssertEqual(controller.pendingRevocations, [revision.id], "\(label): a refused revocation stays pending")
        }
    }
}
