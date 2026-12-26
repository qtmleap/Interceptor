//
//  PluginExecutionDiagnosticsMarkerTests.swift
//  InterceptorTests
//
//  The clear marker and the clear epoch of the outcome records.
//

import Foundation
@testable import Interceptor
import XCTest

/// A clear marker that is damaged or lost.
extension PluginExecutionDiagnosticsStoreTests {
    private var markerURL: URL {
        fileURL.appendingPathExtension("cleared")
    }

    private func publishedHosts() throws -> [String] {
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: fileURL)) as? [String: Any])
        return try XCTUnwrap(envelope["entries"] as? [[String: Any]]).compactMap { $0["host"] as? String }
    }

    /// A writer that still buffers an outcome from before a clear, and the store that cleared.
    private func makeStoresWithAStaleBuffer() throws -> (tunnel: PluginExecutionDiagnosticsStore, app: PluginExecutionDiagnosticsStore) {
        let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        tunnel.record(subject("stale.example.com"), .executed)
        tunnel.waitForBufferedRecords()
        try app.clear()
        return (tunnel, app)
    }

    func testADamagedMarkerRefusesReadsAndPublicationUntilTheNextClear() throws {
        let damages: [(String, () throws -> Void)] = [
            ("malformed", { try Data("{".utf8).write(to: self.markerURL) }),
            ("unreadable", { XCTAssertEqual(chmod(self.markerURL.path, 0), 0) }),
        ]
        for (name, damage) in damages {
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
            let (tunnel, app) = try makeStoresWithAStaleBuffer()
            try damage()

            tunnel.record(subject("damaged.example.com"), .executed)
            tunnel.flush()

            XCTAssertEqual(try publishedHosts(), [], name)
            XCTAssertThrowsError(try app.loadEntries(), name)
            XCTAssertTrue(app.entries().isEmpty, name)

            try app.clear()
            let attributes = try FileManager.default.attributesOfItem(atPath: markerURL.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600, name)
            tunnel.flush()
            XCTAssertEqual(try app.loadEntries(), [], name)
            tunnel.record(subject("later.example.com"), .executed)
            XCTAssertEqual(tunnel.entries().map(\.host), ["later.example.com"], name)
        }
    }

    func testALostMarkerDoesNotBringBackWhatWasCleared() throws {
        let (tunnel, app) = try makeStoresWithAStaleBuffer()
        try FileManager.default.removeItem(at: markerURL)

        tunnel.flush()

        XCTAssertEqual(try publishedHosts(), [])
        XCTAssertTrue(app.entries().isEmpty)
        tunnel.record(subject("later.example.com"), .executed)
        XCTAssertEqual(tunnel.entries().map(\.host), ["later.example.com"])
        XCTAssertEqual(app.entries().map(\.host), ["later.example.com"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path), "A publication puts the marker back")
    }

    /// The buffered outcome is the first there ever was, recorded before any clear.
    func testAFirstOutcomeStaysErasedWhenBothFilesAreLostAfterAClear() throws {
        let (tunnel, app) = try makeStoresWithAStaleBuffer()
        try FileManager.default.removeItem(at: markerURL)
        try FileManager.default.removeItem(at: fileURL)

        tunnel.flush()

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path), "Nothing is published")
        XCTAssertEqual(try app.loadEntries(), [])
        XCTAssertNil(tunnel.publicationError, "An erased outcome is dropped, not retried")
        tunnel.record(subject("later.example.com"), .executed)
        XCTAssertEqual(tunnel.entries().map(\.host), ["later.example.com"])
    }

    func testTheFirstRecordEstablishesAnEpochAndNeverReplacesIt() throws {
        let first = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        first.record(subject("a.example.com"), .executed)
        first.waitForBufferedRecords()

        let established = try XCTUnwrap(epoch(in: markerURL))
        let attributes = try FileManager.default.attributesOfItem(atPath: markerURL.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).record(subject("b.example.com"), .executed)
        first.flush()

        XCTAssertEqual(try epoch(in: markerURL), established)
        XCTAssertEqual(try epoch(in: fileURL), established)
    }

    private func overwriteMarkerWithAnOlderGeneration() throws {
        try Data(#"{"clearGeneration":0}"#.utf8).write(to: markerURL)
    }

    private func generation(in url: URL) throws -> Int? {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return object["clearGeneration"] as? Int
    }

    func testAMarkerBehindTheFileDoesNotBringBackWhatWasCleared() throws {
        let (tunnel, app) = try makeStoresWithAStaleBuffer()
        try overwriteMarkerWithAnOlderGeneration()

        tunnel.flush()

        XCTAssertEqual(try publishedHosts(), [])
        XCTAssertTrue(app.entries().isEmpty)
        XCTAssertEqual(try generation(in: markerURL), 1, "A publication repairs the marker")
        XCTAssertEqual(try generation(in: fileURL), 1)
        tunnel.record(subject("later.example.com"), .executed)
        XCTAssertEqual(tunnel.entries().map(\.host), ["later.example.com"])
    }

    func testAMarkerBehindTheFileNeitherHidesNorReplacesWhatWasPublishedSince() throws {
        let (tunnel, app) = try makeStoresWithAStaleBuffer()
        app.record(subject("newer.example.com"), .executed)
        app.flush()
        try overwriteMarkerWithAnOlderGeneration()

        XCTAssertEqual(try PluginExecutionDiagnosticsStore(fileURL: fileURL).loadEntries().map(\.host), ["newer.example.com"])
        tunnel.flush()

        XCTAssertEqual(try publishedHosts(), ["newer.example.com"])
        XCTAssertEqual(try generation(in: fileURL), 1)
    }

    func testAClearCountsPastTheFileWhenTheMarkerIsDamaged() throws {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        try store.clear()
        try store.clear()
        try Data("{".utf8).write(to: markerURL)

        try store.clear()

        XCTAssertEqual(try generation(in: markerURL), 3)
    }

    private func overwriteGeneration(in url: URL, with generation: Int) throws {
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        object["clearGeneration"] = generation
        try JSONSerialization.data(withJSONObject: object).write(to: url)
    }

    func testAClearRecoversFromACountThatCannotBeRight() throws {
        for (count, next) in [(Int.max, 1), (Int.max - 1, Int.max), (-1, 1), (Int.min, 1)] {
            for (isInMarker, isInFile) in [(true, false), (false, true), (true, true)] {
                let name = "\(count) marker: \(isInMarker) file: \(isInFile)"
                try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
                let (tunnel, app) = try makeStoresWithAStaleBuffer()
                let previous = try XCTUnwrap(epoch(in: markerURL))
                if isInMarker { try overwriteGeneration(in: markerURL, with: count) }
                if isInFile { try overwriteGeneration(in: fileURL, with: count) }

                try app.clear()

                // A count of one file only loses to a greater one of the other.
                let expected = count < 0 && !(isInMarker && isInFile) ? 2 : next
                XCTAssertEqual(try generation(in: markerURL), expected, name)
                XCTAssertEqual(try generation(in: fileURL), expected, name)
                XCTAssertNotEqual(try epoch(in: markerURL), previous, name)
                tunnel.flush()
                XCTAssertEqual(try app.loadEntries(), [], name)
                tunnel.record(subject("later.example.com"), .executed)
                XCTAssertEqual(tunnel.entries().map(\.host), ["later.example.com"], name)
                XCTAssertEqual(app.entries().map(\.host), ["later.example.com"], name)
            }
        }
    }

    private func epoch(in url: URL) throws -> String? {
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        return object["clearEpoch"] as? String
    }

    /// With both files damaged the count starts over, and reaches that of the buffered outcome again.
    func testAnOutcomeFromBeforeAClearStaysErasedAfterBothFilesWereDamaged() throws {
        for clears in [1, 2] {
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
            let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
            let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
            for _ in 0 ..< clears {
                try app.clear()
            }
            tunnel.record(subject("stale.example.com"), .executed)
            tunnel.waitForBufferedRecords()
            let previous = try XCTUnwrap(epoch(in: markerURL))
            try Data("{".utf8).write(to: markerURL)
            try Data("{".utf8).write(to: fileURL)

            for _ in 0 ..< clears {
                try app.clear()
            }
            XCTAssertEqual(try generation(in: markerURL), clears, "The same count as when the outcome was recorded")
            XCTAssertNotEqual(try epoch(in: markerURL), previous)
            XCTAssertEqual(try epoch(in: fileURL), try epoch(in: markerURL))
            tunnel.flush()

            XCTAssertEqual(try publishedHosts(), [], "\(clears)")
            XCTAssertEqual(try app.loadEntries(), [], "\(clears)")
            tunnel.record(subject("later.example.com"), .executed)
            XCTAssertEqual(tunnel.entries().map(\.host), ["later.example.com"], "\(clears)")
        }
    }

    /// Outcomes of the same subject from both sides of such a clear are kept apart while buffered.
    func testOutcomesOfDifferentClearsAreNeverMerged() throws {
        let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        let app = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        try app.clear()
        tunnel.record(subject("a.example.com"), .failed)
        tunnel.waitForBufferedRecords()
        try Data("{".utf8).write(to: markerURL)
        try Data("{".utf8).write(to: fileURL)
        try app.clear()

        tunnel.record(subject("a.example.com"), .executed)
        tunnel.flush()

        XCTAssertEqual(try app.loadEntries().map(\.counts), [["executed": 1]])
    }

    func testALostMarkerIsRestoredFromTheFileWithItsEpoch() throws {
        let tunnel = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()
        try tunnel.clear()
        let cleared = try XCTUnwrap(epoch(in: markerURL))
        try FileManager.default.removeItem(at: markerURL)

        tunnel.record(subject("a.example.com"), .executed)
        tunnel.flush()

        XCTAssertEqual(try epoch(in: markerURL), cleared)
        XCTAssertEqual(try epoch(in: fileURL), cleared)
        XCTAssertEqual(try tunnel.loadEntries().map(\.host), ["a.example.com"])
    }

    /// As written by a version that counted clears without giving them an epoch.
    func testFilesWithoutAClearEpochAreStillReadAndMerged() throws {
        let entries = try JSONEncoder().encode([entry("legacy.example.com", nil, at: 10)])
        let legacy = try Data(#"{"clearGeneration":2,"entries":\#(XCTUnwrap(String(bytes: entries, encoding: .utf8)))}"#.utf8)
        for hasMarker in [true, false] {
            try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try legacy.write(to: fileURL)
            if hasMarker { try Data(#"{"clearGeneration":2}"#.utf8).write(to: markerURL) }
            let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60).warmed()

            XCTAssertEqual(try store.loadEntries().map(\.host), ["legacy.example.com"], "\(hasMarker)")
            store.record(subject("new.example.com"), .executed)
            XCTAssertEqual(store.entries().map(\.host), ["new.example.com", "legacy.example.com"], "\(hasMarker)")
            XCTAssertEqual(try generation(in: markerURL), 2)
            XCTAssertNotNil(try epoch(in: markerURL), "A record starts an epoch, keeping what was published")
            XCTAssertEqual(try epoch(in: fileURL), try epoch(in: markerURL))

            try store.clear()
            try legacy.write(to: fileURL)
            XCTAssertEqual(try store.loadEntries(), [], "\(hasMarker)")
        }
    }

    /// The clock is coarse enough for an arrival and a clear to share a tick, and which was first cannot be told then.
    func testAnOutcomeSharingTheTickAClearStartedOnIsDropped() {
        let clear = PluginExecutionDiagnosticsStore.ClearMarker(clearGeneration: 1, clearEpoch: "epoch", startedAt: 100)
        func belongs(arrivedAt: UInt64) -> Bool {
            PluginExecutionDiagnosticsStore.Arrival(clear: nil, arrivedAt: arrivedAt).belongs(to: clear)
        }

        XCTAssertFalse(belongs(arrivedAt: 99))
        XCTAssertFalse(belongs(arrivedAt: 100))
        XCTAssertTrue(belongs(arrivedAt: 101))
    }
}
