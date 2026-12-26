//
//  PluginExecutionDiagnosticsReadTests.swift
//  InterceptorTests
//
//  Outcomes that cannot be read are not reported as none.
//

import Foundation
@testable import Interceptor
import Mudmouth
import XCTest

extension PluginExecutionDiagnosticsStoreTests {
    private func assertUnreadable(
        _ store: PluginExecutionDiagnosticsStore, with expected: PluginExecutionDiagnosticsError,
        file: StaticString = #filePath, line: UInt = #line,
    ) {
        XCTAssertThrowsError(try store.loadEntries(), file: file, line: line) {
            XCTAssertEqual($0 as? PluginExecutionDiagnosticsError, expected, file: file, line: line)
        }
        XCTAssertTrue(store.entries().isEmpty, file: file, line: line)
    }

    func testAMissingFileReadsAsNoOutcomes() throws {
        XCTAssertEqual(try PluginExecutionDiagnosticsStore(fileURL: fileURL).loadEntries(), [])
        XCTAssertEqual(try PluginExecutionDiagnosticsStore(storage: .disabled).loadEntries(), [])
    }

    func testAnUnreachableContainerThrowsRatherThanReadAsEmpty() {
        assertUnreadable(PluginExecutionDiagnosticsStore(storage: .unavailable), with: .storageUnavailable)
        assertUnreadable(PluginExecutionDiagnosticsStore(sharedFileURL: { nil }), with: .storageUnavailable)
    }

    func testALockTimeoutThrowsRatherThanReadAsEmpty() throws {
        let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60, lockTimeout: 0.2)
        store.record(subject("a.example.com"), .executed)
        store.flush()
        try holdLock(at: XCTUnwrap(store.lockURL))

        XCTAssertThrowsError(try store.loadEntries()) {
            XCTAssertEqual($0 as? SharedStoreLockError, .lockTimeout)
        }
        XCTAssertTrue(store.entries().isEmpty)
    }

    func testADamagedFileThrowsRatherThanReadAsEmptyUntilItIsReplaced() throws {
        let marker = fileURL.appendingPathExtension("cleared")
        let damages = [("malformed", Data("{".utf8)), ("oversized", Data(repeating: 0x20, count: 256 * 1_024 + 1))]
        for (name, damage) in damages {
            for hasMarker in [true, false] {
                try? FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
                let store = PluginExecutionDiagnosticsStore(fileURL: fileURL, flushDelay: 60)
                try store.clear()
                if !hasMarker { try FileManager.default.removeItem(at: marker) }
                try damage.write(to: fileURL)

                XCTAssertThrowsError(try store.loadEntries(), "\(name) \(hasMarker)") {
                    XCTAssertEqual($0 as? PluginExecutionDiagnosticsError, .damagedFile, "\(name) \(hasMarker)")
                }
                // A publication still replaces it.
                store.record(subject("later.example.com"), .executed)
                XCTAssertEqual(try store.loadEntries().map(\.host), ["later.example.com"], "\(name) \(hasMarker)")
            }
        }
    }

    func testTheRowKeepsAnOutcomeThroughATransientFailureOnly() {
        let shown = PluginLastOutcomeState.loaded(entry("a.example.com", nil, at: 10))
        let busy = Result<PluginDiagnosticEntry?, any Error>.failure(SharedStoreLockError.lockTimeout)
        XCTAssertEqual(shown.applying(busy), shown)
        XCTAssertEqual(PluginLastOutcomeState.loading.applying(busy), .unreadable)
        XCTAssertEqual(PluginLastOutcomeState.loaded(nil).applying(busy), .unreadable)
        XCTAssertEqual(PluginLastOutcomeState.unreadable.applying(busy), .unreadable)

        for error in [PluginExecutionDiagnosticsError.damagedFile, .storageUnavailable] {
            XCTAssertEqual(shown.applying(.failure(error)), .unreadable)
        }
        XCTAssertEqual(shown.applying(.failure(CancellationError())), shown)
        XCTAssertEqual(PluginLastOutcomeState.unreadable.applying(.success(nil)), .loaded(nil))
    }

    func testTheReadFailuresAreDescribedInBothLanguages() throws {
        for language in ["en", "ja"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: language, ofType: "lproj"))
            let bundle = try XCTUnwrap(Bundle(path: path))
            for key in ["PLUGIN_DIAGNOSTICS_DAMAGED", "PLUGIN_RESULT_UNREADABLE"] {
                XCTAssertNotEqual(bundle.localizedString(forKey: key, value: "missing", table: nil), "missing", "\(language) \(key)")
            }
        }
    }
}
