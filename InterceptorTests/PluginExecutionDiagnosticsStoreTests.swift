//
//  PluginExecutionDiagnosticsStoreTests.swift
//  InterceptorTests
//
//  Bounded, body-free outcome records.
//

import Foundation
@testable import Interceptor
import XCTest

final class PluginExecutionDiagnosticsStoreTests: XCTestCase {
    private var fileURL: URL!

    override func setUp() {
        fileURL = URL.temporaryDirectory.appending(path: "Diagnostics-\(UUID().uuidString)/diagnostics.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
    }

    private func subject(_ host: String, _ pluginID: String? = nil) -> PluginDiagnosticSubject {
        PluginDiagnosticSubject(host: host, pluginID: pluginID)
    }

    func testAggregatesPerHostAndPluginAcrossInstances() throws {
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        let first = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60)
        first.record(subject("a.example.com"), .executed, at: start)
        first.record(subject("a.example.com"), .executed, at: start.addingTimeInterval(1))
        first.record(subject("a.example.com", "plugin|1"), .failed, at: start)
        first.flush()
        let second = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60)
        second.record(subject("a.example.com"), .timedOut, at: start.addingTimeInterval(2))

        let entries = second.entries()

        XCTAssertEqual(entries.count, 2)
        let host = try XCTUnwrap(entries.first { $0.pluginID == nil })
        XCTAssertEqual(host.counts, ["executed": 2, "timedOut": 1])
        XCTAssertEqual(host.lastOutcome, .timedOut)
        XCTAssertEqual(host.lastAt, start.addingTimeInterval(2))
        XCTAssertEqual(entries.first { $0.pluginID == "plugin|1" }?.lastOutcome, .failed)
    }

    func testEntryCountAndNameLengthAreBounded() {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60)
        let start = Date(timeIntervalSince1970: 1_750_000_000)
        for index in 0 ..< PluginExecutionDiagnosticsStore.maxEntries + 20 {
            store.record(subject("h\(index).example.com"), .failed, at: start.addingTimeInterval(Double(index)))
        }
        store.flush()
        store.record(subject(String(repeating: "x", count: 1_000)), .failed, at: start.addingTimeInterval(1_000))

        let entries = store.entries()

        XCTAssertEqual(entries.count, PluginExecutionDiagnosticsStore.maxEntries)
        XCTAssertEqual(entries.first?.host.count, 253)
        XCTAssertFalse(entries.contains { $0.host == "h0.example.com" }, "The oldest entries are dropped")
    }

    func testPersistedFileHoldsOnlyAggregates() throws {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60)
        store.record(subject("a.example.com", "plugin|1"), .rejectedBusy)
        store.flush()

        let persisted = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [[String: Any]])

        XCTAssertEqual(persisted.count, 1)
        XCTAssertEqual(persisted.first.map { Set($0.keys) }, ["host", "pluginID", "counts", "lastAt", "lastOutcome"])
    }

    func testLatestEntryPrefersTheNewestOwnOrDeclaredHost() {
        func entry(_ host: String, _ pluginID: String?, at seconds: TimeInterval) -> PluginDiagnosticEntry {
            PluginDiagnosticEntry(
                host: host, pluginID: pluginID, counts: ["failed": 1],
                lastAt: Date(timeIntervalSince1970: seconds), lastOutcome: .failed,
            )
        }
        let entries = [
            entry("declared.example.com", nil, at: 10),
            entry("elsewhere.example.com", "mine", at: 20),
            entry("declared.example.com", "other", at: 30),
            entry("elsewhere.example.com", nil, at: 40),
        ]

        let latest = PluginDiagnosticEntry.latest(in: entries, revisionID: "mine", hosts: ["declared.example.com"])

        XCTAssertEqual(latest, entries[1])
    }
}
