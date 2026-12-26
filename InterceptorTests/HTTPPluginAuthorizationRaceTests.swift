//
//  HTTPPluginAuthorizationRaceTests.swift
//  InterceptorTests
//
//  Consent withdrawal and phase cancellation while an authorization waits for the activation store.
//

@testable import AutomationCore
import AutomationRuntime
@testable import Interceptor
import MudmouthHTTPHooks
import os
import XCTest

final class HTTPPluginAuthorizationRaceTests: XCTestCase, @unchecked Sendable {
    /// Holds one chosen read of the activation file, which keeps the store's caller suspended.
    private final class HeldRead: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (remaining: 0, isHeld: false))
        private let released = DispatchSemaphore(value: 0)

        func arm(_ read: Int) {
            state.withLock { $0 = (read, false) }
        }

        func read() {
            let holds = state.withLock { state in
                guard state.remaining > 0 else { return false }
                state.remaining -= 1
                state.isHeld = state.remaining == 0
                return state.isHeld
            }
            // Bounded, so that a failure cannot hang.
            if holds { _ = released.wait(timeout: .now() + 10) }
        }

        func release() {
            released.signal()
        }

        func waitUntilHeld() async {
            for _ in 0 ..< 500 {
                if state.withLock({ $0.isHeld }) { return }
                try? await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("the chosen read never happened")
        }
    }

    private struct Harness {
        let processor: HTTPPluginProcessor
        let transport: FetchStubTransport
        let read: HeldRead
        let consent: OSAllocatedUnfairLock<Bool>
    }

    private func harness(callback: String, phase: String = "onLeave") async throws -> Harness {
        let directory = URL.temporaryDirectory.appending(path: "AuthorizationRace-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "active.json")
        let package = try OutboundAppFixtures.package(callback: callback, phase: phase)
        let (writer, revisions) = try await AutomationFixtures.activationContext(packages: [package], activationURL: url)
        var snapshot = try await writer.snapshot()
        for revision in revisions {
            snapshot = try await writer.activate(revision.package, revisionID: revision.id, expectedGeneration: snapshot.generation)
        }
        let read = HeldRead()
        let store = PluginActivationStore(fileURL: url, writer: { try $0.replace(with: $1) }, reader: {
            read.read()
            return try $0.read(maximumBytes: PluginActivationStore.maxBytes)
        })
        let consent = OSAllocatedUnfairLock(initialState: true)
        let transport = FetchStubTransport()
        let processor = HTTPPluginProcessor(store: store, snapshot: snapshot, hasCaptureConsent: { consent.withLock { $0 } },
                                            outboundTransport: transport)
        addTeardownBlock { processor.shutdown() }
        return Harness(processor: processor, transport: transport, read: read, consent: consent)
    }

    private static let send = "Interceptor.send('profile',{headers:{authorization:'Bearer token'}});"
    private static let fetch = "return (async()=>{await fetch('https://secondary.example.com/profile');})();"

    private func process(_ harness: Harness, _ phase: HTTPPluginPhase) -> Task<Data?, any Error> {
        let request = HTTPPluginRequest(id: UUID(), method: "GET", host: "api.example.com", path: "/credentials",
                                        headers: [:], body: Data())
        let response = HTTPPluginResponse(status: 200, headers: [:], body: Data(#"{"accessToken":"token"}"#.utf8))
        return Task { try await harness.processor.process(phase, request: request, response: response) }
    }

    private func assertNothingSent(_ harness: Harness, file: StaticString = #filePath, line: UInt = #line) async {
        try? await Task.sleep(for: .milliseconds(200))
        XCTAssertTrue(harness.transport.performed.isEmpty, file: file, line: line)
        XCTAssertTrue(harness.transport.fetched.isEmpty, file: file, line: line)
    }

    func testConsentWithdrawnDuringTheActivationReadIsNotAuthorized() async throws {
        let harness = try await harness(callback: Self.send)
        harness.read.arm(1)
        let authorization = Task { await harness.processor.isAuthorized() }
        await harness.read.waitUntilHeld()

        harness.consent.withLock { $0 = false }
        harness.read.release()

        let isAuthorized = await authorization.value
        XCTAssertFalse(isAuthorized)
    }

    func testShutdownDuringTheActivationReadIsNotAuthorized() async throws {
        let harness = try await harness(callback: Self.send)
        harness.read.arm(1)
        let authorization = Task { await harness.processor.isAuthorized() }
        await harness.read.waitUntilHeld()

        harness.processor.shutdown()
        harness.read.release()

        let isAuthorized = await authorization.value
        XCTAssertFalse(isAuthorized)
    }

    func testConsentWithdrawnDuringTheFinalActivationReadSendsNothing() async throws {
        let harness = try await harness(callback: Self.send, phase: "onEnter")
        // Admission, revision, VM result, end of the phase, then the final one before anything is submitted.
        harness.read.arm(5)
        let phase = process(harness, .responseEnter)
        await harness.read.waitUntilHeld()

        harness.consent.withLock { $0 = false }
        harness.read.release()

        do {
            _ = try await phase.value
            XCTFail("a withdrawn consent must fail the phase")
        } catch { XCTAssertEqual(error as? HTTPPluginProcessor.Failure, .revoked) }
        await assertNothingSent(harness)
    }

    /// `finalRead` is the read of the last authorization before the work of the phase is submitted.
    private func assertCancellationSubmitsNothing(_ phase: HTTPPluginPhase, callback: String, hook: String, finalRead: Int) async throws {
        let harness = try await harness(callback: callback, phase: hook)
        harness.read.arm(finalRead)
        let task = process(harness, phase)
        await harness.read.waitUntilHeld()

        task.cancel()
        harness.read.release()

        do {
            _ = try await task.value
            XCTFail("a cancelled phase must not commit")
        } catch { XCTAssertEqual(error as? JavaScriptExecutionError, .cancelled) }
        await assertNothingSent(harness)
    }

    func testAnEnterPhaseCancelledDuringItsFinalAuthorizationSubmitsNothing() async throws {
        try await assertCancellationSubmitsNothing(.responseEnter, callback: Self.send, hook: "onEnter", finalRead: 5)
    }

    func testALeavePhaseCancelledDuringItsFinalAuthorizationSubmitsNoSend() async throws {
        try await assertCancellationSubmitsNothing(.responseLeave, callback: Self.send, hook: "onLeave", finalRead: 5)
    }

    func testALeavePhaseCancelledDuringItsFinalAuthorizationStartsNoFetchRun() async throws {
        // A deferred hook has no VM result to authorize yet, hence one read less.
        try await assertCancellationSubmitsNothing(.responseLeave, callback: Self.fetch, hook: "onLeave", finalRead: 4)
    }

    func testACancelledCallerIsAdmittedByNeitherDispatcher() async throws {
        let transport = OutboundRecordingTransport()
        let outbound = HTTPPluginOutboundDispatcher(transport: transport)
        let fetch = HTTPPluginFetchDispatcher()
        defer {
            outbound.shutdown()
            fetch.shutdown()
        }
        let intent = try OutboundAppFixtures.intent()
        let gate = FetchGate()
        let caller = Task {
            await gate.wait()
            return (outbound.submit([intent], isAuthorized: { true }), fetch.submit {})
        }
        caller.cancel()
        await gate.open()

        let (sends, isFetchAdmitted) = await caller.value

        XCTAssertEqual(sends, 0)
        XCTAssertFalse(isFetchAdmitted)
        XCTAssertTrue(transport.requests.isEmpty)
    }
}
