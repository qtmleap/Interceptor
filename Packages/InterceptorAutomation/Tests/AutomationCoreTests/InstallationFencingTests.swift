@testable import AutomationCore
import Foundation
import XCTest

private struct Lapsed: Error, Equatable {}

private final class Lapse: @unchecked Sendable {
    private let lock = NSLock()
    private var lapsed = false
    private var asked = 0
    var isLapsed: Bool { get { lock.withLock { lapsed } } set { lock.withLock { lapsed = newValue } } }
    var count: Int { lock.withLock { asked } }
    func check() throws {
        try lock.withLock {
            asked += 1
            if lapsed { throw Lapsed() }
        }
    }
}

private final class Consent: @unchecked Sendable {
    private let lock = NSLock()
    private var granted = true
    var isGranted: Bool { lock.withLock { granted } }
    func withdraw() { lock.withLock { granted = false } }
}

/// A writer that may no longer commit leaves the activation document exactly as it was.
final class InstallationFencingTests: AutomationTestCase {
    private func shared(_ catalog: URL) -> URL { catalog.appendingPathExtension("activation") }
    private func coordinator(_ catalog: URL, _ lapse: Lapse) -> InstallationCoordinator {
        InstallationCoordinator(catalogURL: catalog, activationURL: shared(catalog)).fenced { try lapse.check() }
    }

    private func package(_ source: String = "// original") throws -> PluginPackage {
        try PluginPackage.validate(Data("""
        {"manifest":{"schemaVersion":2,"id":"\(pluginID.uuidString)","name":"P","version":"1.0.0",
        "matches":[{"hosts":["example.com"],"methods":["GET"],"path":{"kind":"exact","value":"/"},"hooks":{"request":{"onEnter":"a.js"}}}],
        "read":{"metadata":[],"headers":[],"queryKeys":[],"body":{"mode":"none"}},
        "write":{"requestBody":false,"responseBody":false},"endpointBindings":[],"settings":{}},"sourceFiles":{"a.js":"\(source)"}}
        """.utf8))
    }

    private func request(_ p: PluginPackage, file: URL, sequence: Int) async throws -> InstallationRequest {
        let s = try snap(indexJSON(sequence: sequence, pkg: p.bytes))
        let r = try await AutomationStore(fileURL: file).accept(s, acknowledgeUnverified: true, now: now)
        return InstallationRequest(package: p, snapshot: s, expectedSourceGeneration: r.generation, operation: .add)
    }

    /// `p` installed from the repository, which only then can be updated from it.
    private func installed(_ p: PluginPackage, file: URL, _ c: InstallationCoordinator) async throws -> InstallationState {
        let add = try await request(p, file: file, sequence: 1)
        return try c.batch([add], expectedSelectionGeneration: c.state().selectionGeneration, now: now)
    }

    private func assertLapsed(_ label: String, at url: URL, file: StaticString = #filePath, line: UInt = #line,
                              _ body: () throws -> Void) throws
    {
        let before = try Data(contentsOf: url)
        XCTAssertThrowsError(try body(), label, file: file, line: line) {
            XCTAssertTrue($0 is Lapsed, "\(label): \($0)", file: file, line: line)
        }
        XCTAssertEqual(try Data(contentsOf: url), before, label, file: file, line: line)
    }

    func testEveryGrantChangeOfALapsedWriterLeavesTheDocumentUntouched() async throws {
        let f = tempFile(), lapse = Lapse(), c = coordinator(f, lapse), p = try package(), next = try package("// next")
        let imported = try await installed(p, file: f, c)
        let id = imported.installed[0].id, selection = imported.selectionGeneration
        let approval = InstallationApproval(packageBytes: p.bytes, expectedGrantGeneration: imported.activation.generation)

        lapse.isLapsed = true
        try assertLapsed("activate", at: shared(f)) {
            _ = try c.activate(revisionID: id, expectedSelectionGeneration: selection, approval: approval, captureConsent: { true })
        }
        lapse.isLapsed = false
        let active = try c.activate(revisionID: id, expectedSelectionGeneration: selection, approval: approval,
                                    captureConsent: { true })
        let update = try await request(next, file: f, sequence: 2)
        let updated = InstallationApproval(packageBytes: next.bytes, expectedGrantGeneration: active.activation.generation)

        lapse.isLapsed = true
        try assertLapsed("deactivate", at: shared(f)) {
            _ = try c.deactivate(revisionID: id, expectedSelectionGeneration: active.selectionGeneration)
        }
        try assertLapsed("deactivateAll", at: shared(f)) { _ = try c.deactivateAll() }
        try assertLapsed("delete", at: shared(f)) {
            _ = try c.delete(revisionID: id, expectedSelectionGeneration: active.selectionGeneration)
        }
        try assertLapsed("update", at: shared(f)) {
            _ = try c.update(update, baseRevisionID: id, expectedSelectionGeneration: active.selectionGeneration,
                             approval: updated, now: now, captureConsent: { true })
        }
        XCTAssertEqual(try c.state().activation, active.activation)
    }

    /// Lapses after the first ask, while the catalog is staged, so only the ask before the publication can see it.
    func testALapseWhileTheCatalogIsStagedStillKeepsThePublicationOut() async throws {
        let f = tempFile(), lapse = Lapse(), c = coordinator(f, Lapse()), p = try package(), next = try package("// next")
        var state = try await installed(p, file: f, c)
        state = try c.activate(revisionID: state.installed[0].id, expectedSelectionGeneration: state.selectionGeneration,
                               approval: .init(packageBytes: p.bytes, expectedGrantGeneration: state.activation.generation),
                               captureConsent: { true })
        let update = try await request(next, file: f, sequence: 2)
        let stalling = InstallationCoordinator(catalogURL: f, activationURL: shared(f),
                                               catalogWriter: { try $0.replace(with: $1); lapse.isLapsed = true },
                                               activationWriter: { try $0.replace(with: $1) }).fenced { try lapse.check() }

        try assertLapsed("update", at: shared(f)) {
            _ = try stalling.update(update, baseRevisionID: state.installed[0].id,
                                    expectedSelectionGeneration: state.selectionGeneration,
                                    approval: .init(packageBytes: next.bytes, expectedGrantGeneration: state.activation.generation),
                                    now: now, captureConsent: { true })
        }
        XCTAssertEqual(lapse.count, 2)
    }

    /// The writer is suspended past its lease with the whole document staged, synced and closed, and only the rename
    /// left to do.
    func testALapseBetweenTheStagedFileAndTheRenameLeavesTheDocumentUntouched() async throws {
        let f = tempFile(), lapse = Lapse(), p = try package()
        let c = coordinator(f, Lapse())
        var state = try await installed(p, file: f, c)
        state = try c.activate(revisionID: state.installed[0].id, expectedSelectionGeneration: state.selectionGeneration,
                               approval: .init(packageBytes: p.bytes, expectedGrantGeneration: state.activation.generation),
                               captureConsent: { true })
        let directory = shared(f).deletingLastPathComponent(), prefix = ".\(shared(f).lastPathComponent)."
        @Sendable func staged() -> [URL] {
            let all = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            return all.filter { $0.lastPathComponent.hasPrefix(prefix) && $0.pathExtension == "tmp" }
        }
        let suspended = InstallationCoordinator(
            catalogURL: f, activationURL: shared(f), catalogWriter: { try $0.replace(with: $1) },
            activationWriter: { file, data in
                try file.replace(with: data) {
                    XCTAssertEqual(staged().compactMap { try? Data(contentsOf: $0) }, [data], "nothing is left to write")
                    XCTAssertEqual(lapse.count, 1, "the earlier ask passed")
                    lapse.isLapsed = true
                }
            },
        ).fenced { try lapse.check() }

        try assertLapsed("deactivate", at: shared(f)) {
            _ = try suspended.deactivate(revisionID: state.installed[0].id,
                                         expectedSelectionGeneration: state.selectionGeneration)
        }
        XCTAssertEqual(lapse.count, 2)
        XCTAssertEqual(staged(), [], "the refused file is not left behind")
    }

    /// Withdraws `consent` with the document staged and only the rename left, then expects `body` to leave it alone.
    private func assertWithdrawnBeforeTheRename(
        _ label: String, catalog f: URL,
        _ body: (InstallationCoordinator, _ captureConsent: @escaping @Sendable () -> Bool) throws -> InstallationState,
    ) throws {
        let consent = Consent(), lapse = Lapse()
        let directory = shared(f).deletingLastPathComponent(), prefix = ".\(shared(f).lastPathComponent)."
        @Sendable func staged() -> [String] {
            let all = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            return all.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".tmp") }
        }
        let withdrawing = InstallationCoordinator(
            catalogURL: f, activationURL: shared(f), catalogWriter: { try $0.replace(with: $1) },
            activationWriter: { file, data in
                try file.replace(with: data) {
                    XCTAssertEqual(staged().count, 1, "\(label): the document is staged")
                    XCTAssertTrue(consent.isGranted, "\(label): consent held until now")
                    consent.withdraw()
                }
            },
        ).fenced { try lapse.check() }
        let before = try Data(contentsOf: shared(f))

        XCTAssertThrowsError(try body(withdrawing) { consent.isGranted }, label) {
            XCTAssertEqual($0 as? InstallationError, .consentRequired, label)
        }
        XCTAssertFalse(consent.isGranted, "\(label): the rename was reached")
        XCTAssertEqual(try Data(contentsOf: shared(f)), before, label)
        XCTAssertEqual(staged(), [], "\(label): the refused file is not left behind")
    }

    func testConsentWithdrawnBetweenTheStagedFileAndTheRenameGrantsNoActivation() async throws {
        let f = tempFile(), p = try package()
        let c = coordinator(f, Lapse())
        let state = try await installed(p, file: f, c)

        try assertWithdrawnBeforeTheRename("activate", catalog: f) {
            try $0.activate(revisionID: state.installed[0].id, expectedSelectionGeneration: state.selectionGeneration,
                            approval: .init(packageBytes: p.bytes, expectedGrantGeneration: state.activation.generation),
                            captureConsent: $1)
        }
        XCTAssertEqual(try c.state().activation, state.activation)
    }

    func testConsentWithdrawnBetweenTheStagedFileAndTheRenameKeepsAnEnabledUpdateOut() async throws {
        let f = tempFile(), p = try package(), next = try package("// next")
        let c = coordinator(f, Lapse())
        var state = try await installed(p, file: f, c)
        state = try c.activate(revisionID: state.installed[0].id, expectedSelectionGeneration: state.selectionGeneration,
                               approval: .init(packageBytes: p.bytes, expectedGrantGeneration: state.activation.generation),
                               captureConsent: { true })
        let update = try await request(next, file: f, sequence: 2)

        try assertWithdrawnBeforeTheRename("update", catalog: f) {
            try $0.update(update, baseRevisionID: state.installed[0].id,
                          expectedSelectionGeneration: state.selectionGeneration,
                          approval: .init(packageBytes: next.bytes, expectedGrantGeneration: state.activation.generation),
                          now: now, captureConsent: $1)
        }
        XCTAssertEqual(try c.state().activation, state.activation)
    }

    /// Asking for the lease persists it, which can stall long enough for consent to be withdrawn.
    func testConsentWithdrawnWhileTheLeaseIsAskedAtTheRenameGrantsNothing() async throws {
        let f = tempFile(), consent = Consent(), lapse = Lapse(), p = try package()
        let state = try await installed(p, file: f, coordinator(f, Lapse()))
        let stalling = InstallationCoordinator(catalogURL: f, activationURL: shared(f)).fenced {
            try lapse.check()
            if lapse.count == 2 {
                consent.withdraw()
            }
        }
        let before = try Data(contentsOf: shared(f))

        XCTAssertThrowsError(try stalling.activate(
            revisionID: state.installed[0].id, expectedSelectionGeneration: state.selectionGeneration,
            approval: .init(packageBytes: p.bytes, expectedGrantGeneration: state.activation.generation),
            captureConsent: { consent.isGranted },
        )) {
            XCTAssertEqual($0 as? InstallationError, .consentRequired)
        }
        XCTAssertEqual(lapse.count, 2, "the lease was asked at the rename")
        XCTAssertEqual(try Data(contentsOf: shared(f)), before)
    }

    /// As on expiry of background time: the wait ends at once and the lock is never taken.
    func testCancellingAWaitForTheCatalogLockEndsItWithoutRunningTheTransaction() async throws {
        let f = tempFile(), p = try package()
        let c = coordinator(f, Lapse())
        var state = try await installed(p, file: f, c)
        state = try c.activate(revisionID: state.installed[0].id, expectedSelectionGeneration: state.selectionGeneration,
                               approval: .init(packageBytes: p.bytes, expectedGrantGeneration: state.activation.generation),
                               captureConsent: { true })
        let (id, selection) = (state.installed[0].id, state.selectionGeneration)
        let before = try Data(contentsOf: shared(f))
        let held = open(f.appendingPathExtension("lock").path, O_RDWR | O_CREAT, 0o600)
        XCTAssertGreaterThanOrEqual(held, 0)
        defer { close(held) }
        XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)

        let worker = Task.detached { try c.deactivate(revisionID: id, expectedSelectionGeneration: selection) }
        try await Task.sleep(nanoseconds: 100_000_000)
        worker.cancel()
        // Still held here, so a worker that kept waiting would end with `saveFailed`.
        do {
            _ = try await worker.value
            XCTFail("a cancelled writer must not commit")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(try Data(contentsOf: shared(f)), before)

        XCTAssertEqual(flock(held, LOCK_UN), 0)
        let cancelled = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            _ = try c.deactivate(revisionID: id, expectedSelectionGeneration: selection)
        }
        cancelled.cancel()
        do {
            try await cancelled.value
            XCTFail("a free lock is not taken either")
        } catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(try Data(contentsOf: shared(f)), before)
    }

    /// A cancelled caller can still read what is there.
    func testACancelledTaskStillLoadsTheCatalog() async throws {
        let f = tempFile()
        let bytes = try package().bytes
        _ = try await AutomationStore(fileURL: f).importLocal(bytes)
        let reading = Task.detached {
            while !Task.isCancelled { await Task.yield() }
            return try await AutomationStore(fileURL: f).load().revisions.count
        }
        reading.cancel()
        let count = try await reading.value
        XCTAssertEqual(count, 1)
    }

    /// The barrier that initializes a legacy document is a write of it too.
    func testALapsedWriterDoesNotWriteTheBarrierOverALegacyDocument() async throws {
        let f = tempFile(), lapse = Lapse(), p = try package()
        let revision = try await AutomationStore(fileURL: f).importLocal(p.bytes)
        let store = PluginActivationStore(fileURL: shared(f), catalogURL: f)
        let granted = try await store.activate(p, revisionID: revision.id, expectedGeneration: store.snapshot().generation)
        lapse.isLapsed = true

        try assertLapsed("coordinator", at: shared(f)) { _ = try coordinator(f, lapse).deactivateAll() }
        let before = try Data(contentsOf: shared(f))
        do {
            _ = try await store.revoke(revisionID: revision.id) { try lapse.check() }
            XCTFail("a lapsed writer must not revoke")
        } catch { XCTAssertTrue(error is Lapsed, "\(error)") }
        XCTAssertEqual(try Data(contentsOf: shared(f)), before)
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared(f).appendingPathExtension("initialized").path))
        let current = try await store.snapshot()
        XCTAssertEqual(current, granted)
    }

    /// The grant store on its own asks with the file staged, so a lapse just before the rename keeps it out.
    func testTheGrantStoreAsksWithTheDocumentStaged() async throws {
        let f = tempFile(), p = try package()
        let revision = try await AutomationStore(fileURL: f).importLocal(p.bytes)
        let store = PluginActivationStore(fileURL: shared(f))
        let empty = try await store.snapshot()
        let directory = shared(f).deletingLastPathComponent(), prefix = ".\(shared(f).lastPathComponent)."
        @Sendable func staged() -> Int {
            let all = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            return all.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".tmp") }.count
        }

        do {
            _ = try await store.activate(p, revisionID: revision.id, expectedGeneration: empty.generation) {
                XCTAssertEqual(staged(), 1)
                throw Lapsed()
            }
            XCTFail("a lapsed writer must not grant")
        } catch { XCTAssertTrue(error is Lapsed, "\(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared(f).path))
        XCTAssertEqual(staged(), 0)
    }

    func testTheGrantStoreAsksBeforeItWritesAndNotForANoOp() async throws {
        let f = tempFile(), lapse = Lapse(), p = try package()
        let revision = try await AutomationStore(fileURL: f).importLocal(p.bytes)
        let store = PluginActivationStore(fileURL: shared(f))
        let empty = try await store.snapshot()
        lapse.isLapsed = true
        do {
            _ = try await store.activate(p, revisionID: revision.id, expectedGeneration: empty.generation) { try lapse.check() }
            XCTFail("a lapsed writer must not grant")
        } catch { XCTAssertTrue(error is Lapsed, "\(error)") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared(f).path))

        let granted = try await store.activate(p, revisionID: revision.id, expectedGeneration: empty.generation)
        let asked = lapse.count
        let again = try await store.activate(p, revisionID: revision.id, expectedGeneration: granted.generation) { try lapse.check() }
        XCTAssertEqual(again, granted)
        XCTAssertEqual(lapse.count, asked)
    }
}
