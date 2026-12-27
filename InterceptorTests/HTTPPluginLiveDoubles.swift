//
//  HTTPPluginLiveDoubles.swift
//  InterceptorTests
//
//  Values and wrappers shared by the live loopback tests.
//

import AutomationRuntime
import Foundation
@testable import Interceptor
import MudmouthHTTPHooks
import XCTest

enum WireFailure: Error, Equatable { case closed, timeout, invalidCONNECT, invalidResponse }

/// LiveLocked state is only for communication between the test task and NIO loops.
final class LiveLocked<Value>: @unchecked Sendable {
    init(_ value: Value) {
        storage = value
    }

    private let lock = NSLock()
    private var storage: Value
    var value: Value {
        get { lock.withLock { storage } }
        set { lock.withLock { storage = newValue } }
    }

    func update(_ body: (inout Value) -> Void) {
        lock.withLock { body(&storage) }
    }
}

struct PhaseWitness: Sendable {
    let phase: HTTPPluginPhase
    let request: HTTPPluginRequest
    let response: HTTPPluginResponse?
    let error: JavaScriptExecutionError?
}

/// Suspends the transport's final authorization check of one enter phase, which Mudmouth makes in the task that ran it.
final class FinalCheckHold: Sendable {
    let phase: HTTPPluginPhase
    /// What the held check answers once released; `false` takes the authorization away.
    let answer: Bool
    let reached = XCTestExpectation(description: "final check held")
    private let gate = FetchGate()
    private let task = LiveLocked<Int?>(nil)

    init(_ phase: HTTPPluginPhase, answer: Bool = true) {
        self.phase = phase
        self.answer = answer
    }

    func phaseReturned(_ returned: HTTPPluginPhase) {
        guard returned == phase else { return }
        task.value = Self.currentTask
    }

    /// `nil` for every check but the held one.
    func check() async -> Bool? {
        var isHeld = false
        task.update { task in
            isHeld = task != nil && task == Self.currentTask
            if isHeld { task = nil }
        }
        guard isHeld else { return nil }
        reached.fulfill()
        await gate.wait()
        return answer
    }

    func release() async {
        await gate.open()
    }

    private static var currentTask: Int? {
        withUnsafeCurrentTask { $0?.hashValue }
    }
}

/// Wraps the real adapter, never replaces it with a fake processor. Successful leave witnesses
/// prove the selected JavaScript callback completed, including its forwarded/read-only assertions.
final class WitnessingProcessor: HTTPPluginProcessing, @unchecked Sendable {
    init(delegate: HTTPPluginProcessor, afterSuccess: @escaping @Sendable (HTTPPluginPhase) async throws -> Void) {
        self.delegate = delegate
        self.afterSuccess = afterSuccess
    }

    let records = LiveLocked<[PhaseWitness]>([])
    let hold = LiveLocked<FinalCheckHold?>(nil)
    /// Runs once a result's own check has succeeded: the last asynchronous one before the event loop applies it.
    let afterResultAuthorized = LiveLocked<(@Sendable (HTTPPluginPhase) -> Void)?>(nil)
    private let delegate: HTTPPluginProcessor
    private let afterSuccess: @Sendable (HTTPPluginPhase) async throws -> Void
    func matches(_ request: HTTPPluginRequest) -> Bool {
        delegate.matches(request)
    }

    func isAuthorized() async -> Bool {
        if let answer = await hold.value?.check() {
            return answer
        }
        return await delegate.isAuthorized()
    }

    func process(_ phase: HTTPPluginPhase, request: HTTPPluginRequest, response: HTTPPluginResponse?) async throws -> Data? {
        try await witness(phase, request: request, response: response) {
            try await delegate.process(phase, request: request, response: response)
        }
    }

    /// Forwarded as it is, so that the transport decides whether `onAccept` runs.
    func processEnter(_ phase: HTTPPluginPhase, request: HTTPPluginRequest,
                      response: HTTPPluginResponse?) async throws -> HTTPPluginEnterResult
    {
        // The transport cancels a phase it abandons. A held one finishes nevertheless, so that there is a result to discard.
        let isShielded = hold.value?.phase == phase
        var result = try await witness(phase, request: request, response: response) {
            guard isShielded else { return try await delegate.processEnter(phase, request: request, response: response) }
            return try await Task { [delegate] in
                try await delegate.processEnter(phase, request: request, response: response)
            }.value
        }
        hold.value?.phaseReturned(phase)
        if let then = afterResultAuthorized.value, let isAuthorized = result.isAuthorized {
            result.isAuthorized = {
                let answer = await isAuthorized()
                if answer {
                    then(phase)
                }
                return answer
            }
        }
        return result
    }

    private func witness<Result>(_ phase: HTTPPluginPhase, request: HTTPPluginRequest, response: HTTPPluginResponse?,
                                 _ run: () async throws -> Result) async throws -> Result
    {
        do {
            let result = try await run()
            try await afterSuccess(phase)
            records.update { $0.append(PhaseWitness(phase: phase, request: request, response: response, error: nil)) }
            return result
        } catch {
            records.update { $0.append(PhaseWitness(phase: phase, request: request, response: response,
                                                    error: error as? JavaScriptExecutionError ?? .internalFailure)) }
            throw error
        }
    }
}

struct WireResponse: Sendable {
    let status: Int
    let body: Data
    let informationalStatuses: [Int]
}

struct OriginRequest: Sendable {
    let hostHeader: String?
    let body: Data
    let method: String
    let path: String
    let headers: [String: String]
}

/// Only the socket mapping and fixture trust root are injected; delivery uses the production transport.
final class LiveOutboundTransport: HTTPPluginOutboundTransport, @unchecked Sendable {
    private let target = LiveLocked<HTTPPluginDirectTransport?>(nil)
    func use(_ transport: HTTPPluginDirectTransport) { target.update { $0 = transport } }
    func perform(_ request: HTTPPluginOutboundRequest, isAuthorized: @escaping @Sendable () async -> Bool) async -> HTTPPluginOutboundOutcome {
        guard let transport = target.value else { return .failed }
        return await transport.perform(request, isAuthorized: isAuthorized)
    }
}

struct LiveDestination: Sendable { let host: String; let port: Int }
