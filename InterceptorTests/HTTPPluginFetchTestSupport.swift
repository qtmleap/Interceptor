import Foundation
@testable import Interceptor
import XCTest

actor FetchGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened {
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

final class FetchFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var isSet = false
    var value: Bool {
        lock.withLock { isSet }
    }

    func set() {
        lock.withLock { isSet = true }
    }
}

final class FetchCompletions: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [HTTPPluginFetchDispatcher.Completion] = []
    var values: [HTTPPluginFetchDispatcher.Completion] {
        lock.withLock { storage }
    }

    func append(_ value: HTTPPluginFetchDispatcher.Completion) {
        lock.withLock { storage.append(value) }
    }
}

/// Like the real transport, a fetch is refused when authorization is already gone and only authorized calls are recorded.
final class FetchStubTransport: HTTPPluginOutboundTransport, @unchecked Sendable {
    typealias Handler = @Sendable (HTTPPluginOutboundRequest) async -> HTTPPluginFetchOutcome
    private let lock = NSLock()
    private var handler: Handler
    private var fetchedStorage: [HTTPPluginOutboundRequest] = []
    private var performedStorage: [HTTPPluginOutboundRequest] = []
    /// Holds a legacy send back, to change authorization before it is checked.
    var beforeAuthorizing: @Sendable () async -> Void = {}

    init(handler: @escaping Handler = { _ in .response(status: 200, body: Data()) }) {
        self.handler = handler
    }

    var fetched: [HTTPPluginOutboundRequest] {
        lock.withLock { fetchedStorage }
    }

    var performed: [HTTPPluginOutboundRequest] {
        lock.withLock { performedStorage }
    }

    func setHandler(_ handler: @escaping Handler) {
        lock.withLock { self.handler = handler }
    }

    func waitUntilEntered(_ count: Int) async {
        for _ in 0 ..< 500 where fetched.count < count {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertGreaterThanOrEqual(fetched.count, count)
    }

    func perform(_ request: HTTPPluginOutboundRequest,
                 isAuthorized: @escaping @Sendable () async -> Bool) async -> HTTPPluginOutboundOutcome
    {
        await beforeAuthorizing()
        guard await isAuthorized() else { return .rejected }
        lock.withLock { performedStorage.append(request) }
        return .response(200)
    }

    func fetch(_ request: HTTPPluginOutboundRequest, timeoutMilliseconds: Int, maxResponseBytes: Int,
               isAuthorized: @escaping @Sendable () async -> Bool) async -> HTTPPluginFetchOutcome
    {
        guard await isAuthorized() else { return .rejected }
        let current = lock.withLock { () -> Handler in
            fetchedStorage.append(request)
            return handler
        }
        return await current(request)
    }
}
