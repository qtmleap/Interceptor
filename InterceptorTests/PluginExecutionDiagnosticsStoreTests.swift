//
//  PluginExecutionDiagnosticsStoreTests.swift
//  InterceptorTests
//
//  Bounded, body-free outcome records.
//

import Foundation
@testable import Interceptor
import Mudmouth
import os
import XCTest

extension PluginExecutionDiagnosticsStore {
    /// Once it has read the latest clear, as a store that has been running for a moment has. An outcome recorded before
    /// that cannot be told from one a lost clear erased, and is dropped.
    func warmed() -> Self {
        waitForBufferedRecords()
        return self
    }
}

final class PluginExecutionDiagnosticsStoreTests: XCTestCase {
    var fileURL: URL!

    override func setUp() {
        fileURL = URL.temporaryDirectory.appending(path: "Diagnostics-\(UUID().uuidString)/diagnostics.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
    }

    func subject(_ host: String, _ pluginID: String? = nil) -> PluginDiagnosticSubject {
        PluginDiagnosticSubject(host: host, pluginID: pluginID)
    }

    func testAggregatesPerHostAndPluginAcrossInstances() throws {
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        let first = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        first.record(subject("a.example.com"), .executed, at: start)
        first.record(subject("a.example.com"), .executed, at: start.addingTimeInterval(1))
        first.record(subject("a.example.com", "plugin|1"), .failed, at: start)
        first.flush()
        let second = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        second.record(subject("a.example.com"), .timedOut, at: start.addingTimeInterval(2))

        let entries = second.entries()

        XCTAssertEqual(entries.count, 2)
        let host = try XCTUnwrap(entries.first { $0.pluginID == nil })
        XCTAssertEqual(host.counts, ["executed": 2, "timedOut": 1])
        XCTAssertEqual(host.lastOutcome, .timedOut)
        XCTAssertEqual(host.lastAt, start.addingTimeInterval(2))
        let key = PluginExecutionDiagnosticsStore.key(forRevision: "plugin|1")
        XCTAssertEqual(entries.first { $0.pluginID == key }?.lastOutcome, .failed)
    }

    func testEntryCountAndNameLengthAreBounded() {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        for index in 0 ..< PluginExecutionDiagnosticsStore.maxEntries + 20 {
            store.record(subject("h\(index).example.com"), .failed, at: start.addingTimeInterval(Double(index)))
            // No more than the ingress holds are submitted at once.
            store.waitForBufferedRecords()
        }
        store.flush()
        store.record(subject(String(repeating: "x", count: 1_000)), .failed, at: start.addingTimeInterval(1_000))

        let entries = store.entries()

        XCTAssertEqual(entries.count, PluginExecutionDiagnosticsStore.maxEntries)
        XCTAssertEqual(entries.first?.host.count, 253)
        XCTAssertFalse(entries.contains { $0.host == "h0.example.com" }, "The oldest entries are dropped")
    }

    func testPersistedFileHoldsOnlyAggregates() throws {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        store.record(subject("a.example.com", "plugin|1"), .rejectedBusy)
        store.flush()

        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        XCTAssertEqual(Set(envelope.keys), ["clearGeneration", "clearEpoch", "clearStartedAt", "entries"])
        let persisted = try XCTUnwrap(envelope["entries"] as? [[String: Any]])

        XCTAssertEqual(persisted.count, 1)
        XCTAssertEqual(persisted.first.map { Set($0.keys) }, ["host", "pluginID", "counts", "lastAt", "lastOutcome"])
    }

    func entry(_ host: String, _ revisionID: String?, at seconds: TimeInterval) -> PluginDiagnosticEntry {
        PluginDiagnosticEntry(
            host: host, pluginID: revisionID.map(PluginExecutionDiagnosticsStore.key(forRevision:)), counts: ["failed": 1],
            lastAt: Date(timeIntervalSince1970: seconds), lastOutcome: .failed,
        )
    }

    func testLatestEntryPrefersTheRevisionAndNeverTakesAnothers() {
        let entries = [
            entry("declared.example.com", nil, at: 10),
            entry("elsewhere.example.com", "mine", at: 20),
            entry("declared.example.com", "other", at: 30),
            entry("elsewhere.example.com", nil, at: 40),
        ]
        let latest = { (revisionID: String) in
            PluginDiagnosticEntry.latest(in: entries, revisionID: revisionID, hosts: ["declared.example.com"])
        }

        XCTAssertEqual(latest("mine"), entries[1])
        // Only the host-wide entry is left, and it carries no plugin ID so it can be labelled.
        XCTAssertEqual(latest("none"), entries[0])
        XCTAssertNil(PluginDiagnosticEntry.latest(in: [entries[2]], revisionID: "mine", hosts: ["declared.example.com"]))
    }

    /// Official catalog IDs are longer than the 128 characters that used to be kept.
    func testLongRevisionIDsMatchBetweenWriterAndReader() {
        let prefix = "https://raw.githubusercontent.com/example/plugins/main/index.json|\(UUID().uuidString)|"
        let first = prefix + String(repeating: "a", count: 64)
        let second = prefix + String(repeating: "b", count: 64)
        XCTAssertGreaterThan(first.count, 128)
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        store.record(subject("a.example.com", first), .executed)
        store.record(subject("a.example.com", second), .failed)

        let entries = store.entries()

        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(PluginDiagnosticEntry.latest(in: entries, revisionID: first, hosts: [])?.lastOutcome, .executed)
        XCTAssertEqual(PluginDiagnosticEntry.latest(in: entries, revisionID: second, hosts: [])?.lastOutcome, .failed)
    }

    func testClearAlsoDiscardsWhatAnotherWriterStillBuffers() throws {
        let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        tunnel.record(subject("written.example.com"), .executed, at: start)
        tunnel.flush()
        tunnel.record(subject("buffered.example.com"), .executed, at: start.addingTimeInterval(1))
        tunnel.waitForBufferedRecords()

        try app.clear()
        tunnel.flush()

        XCTAssertTrue(app.entries().isEmpty)
        tunnel.record(subject("later.example.com"), .executed, at: start.addingTimeInterval(3))
        XCTAssertEqual(tunnel.entries().map(\.host), ["later.example.com"])
    }

    func testSameSubjectEventsSpanningAClearKeepOnlyTheLaterOnes() throws {
        let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        // Stamped ahead of the clear, as by a clock that was set back later: comparing dates would keep it.
        tunnel.record(subject("a.example.com"), .failed, at: .now.addingTimeInterval(3_600))
        tunnel.waitForBufferedRecords()

        try app.clear()
        let later = Date(timeIntervalSince1970: 1_750_000_000)
        tunnel.record(subject("a.example.com"), .executed, at: later)
        tunnel.flush()

        let entries = app.entries()
        XCTAssertEqual(entries.map(\.counts), [["executed": 1]])
        XCTAssertEqual(entries.first?.lastAt, later)
    }

    /// The writer queue is held back so the event is still unprocessed when the clear runs.
    func testAnEventSubmittedBeforeAClearIsErasedEvenWhenItIsProcessedAfterwards() throws {
        let queue = DispatchQueue(label: "PluginExecutionDiagnosticsStoreTests")
        let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60, queue: queue)
        let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        queue.suspend()
        tunnel.record(subject("a.example.com"), .failed)
        let cleared = Result { try app.clear() }
        queue.resume()
        try cleared.get()

        tunnel.flush()

        XCTAssertTrue(app.entries().isEmpty)
    }

    /// Both stores are stopped at the lock another process would hold, so the clear and the publication overlap.
    func testAClearAndAnOverlappingPublicationNeverRepublishWhatWasCleared() throws {
        let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        tunnel.record(subject("written.example.com"), .executed)
        tunnel.flush()
        tunnel.record(subject("buffered.example.com"), .executed)
        tunnel.waitForBufferedRecords()
        let operations = DispatchGroup()

        try SharedStoreLock.withLock(lockURL: XCTUnwrap(app.lockURL)) {
            DispatchQueue.global().async(group: operations) { tunnel.flush() }
            DispatchQueue.global().async(group: operations) {
                do { try app.clear() } catch { XCTFail("\(error)") }
            }
            XCTAssertEqual(operations.wait(timeout: .now() + 0.2), .timedOut, "Neither may pass a held lock")
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "Nothing is erased without the lock")
        }

        XCTAssertEqual(operations.wait(timeout: .now() + 10), .success)
        XCTAssertTrue(app.entries().isEmpty)
        XCTAssertTrue(tunnel.entries().isEmpty)
    }

    /// As left by a publication that was prepared before the clear and reached the disk after it.
    func testAPublicationFromBeforeAClearIsNeitherReadNorMerged() throws {
        let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        tunnel.record(subject("old.example.com"), .executed)
        tunnel.flush()
        let stale = try Data(contentsOf: fileURL)

        try app.clear()
        try stale.write(to: fileURL)

        XCTAssertTrue(app.entries().isEmpty)
        tunnel.record(subject("new.example.com"), .executed)
        XCTAssertEqual(tunnel.entries().map(\.host), ["new.example.com"])
        XCTAssertEqual(app.entries().map(\.host), ["new.example.com"])
    }

    func testAFileWithoutAGenerationBelongsToTheStateBeforeAnyClear() throws {
        let legacy = try JSONEncoder().encode([entry("legacy.example.com", nil, at: 10)])
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try legacy.write(to: fileURL)
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()

        XCTAssertEqual(store.entries().map(\.host), ["legacy.example.com"])
        try store.clear()
        try legacy.write(to: fileURL)

        XCTAssertTrue(store.entries().isEmpty)
    }

    func testErasureFailuresAreThrownButNothingToEraseIsNot() throws {
        XCTAssertNoThrow(try PluginExecutionDiagnosticsStore(fileURL: fileURL).clear(), "No file yet")

        // A file where the directory belongs makes the erasure fail.
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.removeItem(at: directory)
        try Data().write(to: directory)

        XCTAssertThrowsError(try PluginExecutionDiagnosticsStore(fileURL: fileURL).clear())
    }

    func testAnUnreachableContainerCannotClaimAnErasure() {
        let store = PluginExecutionDiagnosticsStore(sharedFileURL: { nil }, flushDelay: 60)
        store.record(subject("a.example.com"), .executed)

        XCTAssertThrowsError(try store.clear()) {
            XCTAssertEqual($0 as? PluginExecutionDiagnosticsError, .storageUnavailable)
        }
        XCTAssertTrue(store.entries().isEmpty)
    }

    func testADisabledStoreKeepsNothingAndErasesNothing() {
        let store = PluginExecutionDiagnosticsStore(storage: .disabled, flushDelay: 60).warmed()
        store.record(subject("a.example.com"), .executed)

        XCTAssertNoThrow(try store.clear())
        XCTAssertTrue(store.entries().isEmpty)
    }

    func testTheSharedFileSitsBesideTheActivationFile() throws {
        let activation = try XCTUnwrap(AutomationSharedConfiguration.activationURL())
        XCTAssertEqual(
            AutomationSharedConfiguration.diagnosticsFileURL(),
            activation.deletingLastPathComponent().appending(path: "plugin-diagnostics.json"),
        )
    }

    func testTheUnavailableStorageErrorIsDescribedInBothLanguages() throws {
        for language in ["en", "ja"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let key = "PLUGIN_DIAGNOSTICS_STORAGE_UNAVAILABLE"
            let value = try XCTUnwrap(Bundle(path: path)).localizedString(forKey: key, value: "missing", table: nil)
            XCTAssertNotEqual(value, "missing", language)
        }
    }

    /// With the marker in place, `record` does not have to write anything to take an outcome.
    func testAnOutcomeRecordedWhileNotAllowedIsNotPublishedOnceAllowedAgain() throws {
        let isAllowed = OSAllocatedUnfairLock(initialState: true)
        let store = PluginExecutionDiagnosticsStore(
            fileURL: fileURL, flushDelay: 60, isRecordingAllowed: { isAllowed.withLock { $0 } },
        ).warmed()
        try store.clear()
        XCTAssertTrue(FileManager.default.fileExists(atPath: PluginExecutionDiagnosticsStore.markerURL(of: fileURL).path))

        isAllowed.withLock { $0 = false }
        store.record(PluginDiagnosticSubject(host: "denied.example.com", pluginID: nil), .executed)
        store.waitForBufferedRecords()
        isAllowed.withLock { $0 = true }
        store.record(PluginDiagnosticSubject(host: "allowed.example.com", pluginID: nil), .executed)
        store.flush()

        XCTAssertEqual(store.entries().map(\.host), ["allowed.example.com"])
    }

    func testNothingIsWrittenWhileRecordingIsNotAllowed() {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60, isRecordingAllowed: { false }).warmed()
        store.record(subject("a.example.com"), .executed)
        XCTAssertTrue(store.entries().isEmpty)
    }
}
