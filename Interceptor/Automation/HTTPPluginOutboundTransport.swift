import AutomationCore
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOTLS

protocol HTTPPluginOutboundTransport: Sendable {
    func perform(_ request: HTTPPluginOutboundRequest,
                 isAuthorized: @escaping @Sendable () async -> Bool) async -> HTTPPluginOutboundOutcome
    /// Retains the response body (<= `maxResponseBytes`) within `min(timeoutMilliseconds, 5000)`.
    func fetch(_ request: HTTPPluginOutboundRequest, timeoutMilliseconds: Int, maxResponseBytes: Int,
               isAuthorized: @escaping @Sendable () async -> Bool) async -> HTTPPluginFetchOutcome
    /// A transport that also asks `consent` synchronously on its event loop, as the last thing before a request is written.
    func gated(by consent: @escaping @Sendable () -> Bool) -> any HTTPPluginOutboundTransport
}

extension HTTPPluginOutboundTransport {
    /// Test doubles that write nothing have no event loop to gate.
    func gated(by consent: @escaping @Sendable () -> Bool) -> any HTTPPluginOutboundTransport {
        self
    }

    /// Existing test doubles and transports do not support fetch.
    func fetch(_ request: HTTPPluginOutboundRequest, timeoutMilliseconds: Int, maxResponseBytes: Int,
               isAuthorized: @escaping @Sendable () async -> Bool) async -> HTTPPluginFetchOutcome
    {
        .rejected
    }
}

/// Per-exchange response policy. The legacy preset keeps the original 64 KiB wire cap and discards bodies.
struct HTTPPluginExchangeLimits: Sendable {
    static let legacy = HTTPPluginExchangeLimits(wireBytes: 65_536, bodyBytes: nil, deadlineNanoseconds: 3_000_000_000)
    static let maxFetchDeadlineMilliseconds = 5000
    static let maxFetchResponseBytes = 1_048_576

    let wireBytes: Int
    /// Non-nil collects the body (fetch mode): identity encoding is forced and compressed replies are rejected.
    let bodyBytes: Int?
    let deadlineNanoseconds: UInt64

    var isFetch: Bool {
        bodyBytes != nil
    }

    static func fetch(timeoutMilliseconds: Int, maxResponseBytes: Int) -> HTTPPluginExchangeLimits? {
        guard timeoutMilliseconds > 0, maxResponseBytes > 0 else { return nil }
        let cap = min(maxResponseBytes, maxFetchResponseBytes)
        return HTTPPluginExchangeLimits(wireBytes: cap, bodyBytes: cap,
                                        deadlineNanoseconds: UInt64(min(timeoutMilliseconds, maxFetchDeadlineMilliseconds)) * 1_000_000)
    }
}

private struct HTTPPluginExchangeResult: Sendable {
    let outcome: HTTPPluginOutboundOutcome
    let body: Data
    init(_ outcome: HTTPPluginOutboundOutcome, body: Data = Data()) {
        self.outcome = outcome
        self.body = body
    }
}

/// Numeric-IP sockets never consult CFNetwork's PAC/cookie/credential/cache machinery.
/// The TLS peer is authenticated against the manifest hostname, never the resolved IP.
struct HTTPPluginDirectTransport: HTTPPluginOutboundTransport {
    typealias Resolver = @Sendable (String) async throws -> SocketAddress
    private let resolver: Resolver
    private let tlsContext: NIOSSLContext?
    private let permitsTestAddress: Bool
    private var consent: @Sendable () -> Bool = { true }
    /// One shared event loop per extension process, reused across tunnel restarts.
    private static let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)

    init() {
        resolver = { host in try await HTTPPluginDNSLookup(host: host).resolve() }
        var tls = TLSConfiguration.makeClientConfiguration()
        tls.minimumTLSVersion = .tlsv12
        tls.certificateVerification = .fullVerification
        tlsContext = try? NIOSSLContext(configuration: tls)
        permitsTestAddress = false
    }

    #if DEBUG
    /// Test-owned DNS/socket mapping and trust roots; unavailable in release builds.
    /// Keep the bypass disabled to exercise production public-IP/443 admission with a deterministic resolver.
    init(testingResolver: @escaping Resolver, testingTLSContext: NIOSSLContext,
         bypassDestinationPolicyForTesting: Bool = true)
    {
        resolver = testingResolver
        tlsContext = testingTLSContext
        permitsTestAddress = bypassDestinationPolicyForTesting
    }
    #endif

    func gated(by consent: @escaping @Sendable () -> Bool) -> any HTTPPluginOutboundTransport {
        var transport = self
        transport.consent = consent
        return transport
    }

    func perform(_ request: HTTPPluginOutboundRequest,
                 isAuthorized: @escaping @Sendable () async -> Bool) async -> HTTPPluginOutboundOutcome
    {
        await execute(request, limits: .legacy, isAuthorized: isAuthorized).outcome
    }

    func fetch(_ request: HTTPPluginOutboundRequest, timeoutMilliseconds: Int, maxResponseBytes: Int,
               isAuthorized: @escaping @Sendable () async -> Bool) async -> HTTPPluginFetchOutcome
    {
        guard let limits = HTTPPluginExchangeLimits.fetch(timeoutMilliseconds: timeoutMilliseconds,
                                                          maxResponseBytes: maxResponseBytes) else { return .rejected }
        let result = await execute(request, limits: limits, isAuthorized: isAuthorized)
        switch result.outcome {
            case let .response(status): return .response(status: status, body: result.body)
            case .rejected: return .rejected
            case .failed: return .failed
            case .cancelled: return .cancelled
            case .timedOut: return .timedOut
            case .tooLarge: return .tooLarge
        }
    }

    private func execute(_ request: HTTPPluginOutboundRequest, limits: HTTPPluginExchangeLimits,
                         isAuthorized: @escaping @Sendable () async -> Bool) async -> HTTPPluginExchangeResult
    {
        guard request.isValid else { return .init(.rejected) }
        guard !Task.isCancelled else { return .init(.cancelled) }
        // The deadline includes authorization, DNS, TCP, TLS and the entire response.
        return await withTaskGroup(of: HTTPPluginExchangeResult.self) { tasks in
            tasks.addTask { await run(request, limits: limits, isAuthorized: isAuthorized) }
            tasks.addTask {
                do {
                    try await Task.sleep(nanoseconds: limits.deadlineNanoseconds)
                    return .init(.timedOut)
                } catch {
                    return .init(.cancelled)
                }
            }
            let result = await tasks.next() ?? .init(.failed)
            tasks.cancelAll()
            return result
        }
    }

    private func run(_ request: HTTPPluginOutboundRequest, limits: HTTPPluginExchangeLimits,
                     isAuthorized: @escaping @Sendable () async -> Bool) async -> HTTPPluginExchangeResult
    {
        guard await isAuthorized() else { return .init(.rejected) }
        guard !Task.isCancelled else { return .init(.cancelled) }
        guard let tlsContext else { return .init(.failed) }
        do {
            let address = try await resolver(request.host)
            guard !Task.isCancelled else { return .init(.cancelled) }
            guard permitsTestAddress || (address.port == 443 && address.ipAddress.map(HTTPPluginPublicAddress.isAllowed) == true),
                  await isAuthorized()
            else { return .init(.rejected) }
            guard !Task.isCancelled else { return .init(.cancelled) }
            let exchange = HTTPPluginOutboundExchange(loop: Self.group.next(), request: request, limits: limits,
                                                      consent: consent, isAuthorized: isAuthorized)
            return await exchange.perform(address: address, tlsContext: tlsContext)
        } catch is CancellationError {
            return .init(.cancelled)
        } catch {
            return .init(Task.isCancelled ? .cancelled : .failed)
        }
    }
}

/// State and channel ownership live on one NIO event loop. The task's cancellation
/// closes even a connecting/handshaking channel before its caller releases a slot.
private final class HTTPPluginOutboundExchange: @unchecked Sendable {
    let loop: EventLoop
    private let request: HTTPPluginOutboundRequest
    let limits: HTTPPluginExchangeLimits
    private let consent: @Sendable () -> Bool
    private let isAuthorized: @Sendable () async -> Bool
    private let promise: EventLoopPromise<HTTPPluginOutboundOutcome>
    /// Mutated on the event loop only; read after the promise (completed from the loop) resolves.
    private var collected = Data()
    private var channel: Channel?
    private var finished = false
    private var authorizationTask: Task<Void, Never>?

    init(loop: EventLoop, request: HTTPPluginOutboundRequest, limits: HTTPPluginExchangeLimits,
         consent: @escaping @Sendable () -> Bool, isAuthorized: @escaping @Sendable () async -> Bool)
    {
        self.loop = loop
        self.request = request
        self.limits = limits
        self.consent = consent
        self.isAuthorized = isAuthorized
        promise = loop.makePromise(of: HTTPPluginOutboundOutcome.self)
    }

    func perform(address: SocketAddress, tlsContext: NIOSSLContext) async -> HTTPPluginExchangeResult {
        let outcome: HTTPPluginOutboundOutcome = await withTaskCancellationHandler {
            loop.execute {
                guard !self.finished else { return }
                ClientBootstrap(group: self.loop)
                    .connectTimeout(.seconds(3))
                    .channelInitializer { channel in self.configure(channel: channel, tlsContext: tlsContext) }
                    .connect(to: address).whenFailure { _ in self.finish(.failed) }
            }
            return await (try? promise.futureResult.get()) ?? .failed
        } onCancel: {
            self.loop.execute { self.finish(.cancelled) }
        }
        // `finish` runs on the loop before the promise succeeds, so `collected` is final here.
        if case .response = outcome, limits.isFetch {
            return HTTPPluginExchangeResult(outcome, body: collected)
        }
        return HTTPPluginExchangeResult(outcome)
    }

    /// Event-loop only. Returns false once the retained body would exceed the cap.
    func append(_ buffer: ByteBuffer) -> Bool {
        guard let cap = limits.bodyBytes, buffer.readableBytes <= cap - collected.count else { return false }
        collected.append(contentsOf: buffer.readableBytesView)
        return true
    }

    /// Event-loop only. Fetch bodies must be valid UTF-8 for `Response.text()/json()`.
    var collectedIsUTF8: Bool {
        String(data: collected, encoding: .utf8) != nil
    }

    private func configure(channel: Channel, tlsContext: NIOSSLContext) -> EventLoopFuture<Void> {
        self.channel = channel
        guard !finished else { return channel.close() }
        do {
            let pipeline = channel.pipeline.syncOperations
            try pipeline.addHandler(NIOSSLClientHandler(context: tlsContext, serverHostname: request.host))
            try pipeline.addHandler(HTTPPluginOutboundWireLimit(exchange: self))
            try pipeline.addHandler(HTTPRequestEncoder())
            try pipeline.addHandler(ByteToMessageHandler(HTTPResponseDecoder(leftOverBytesStrategy: .dropBytes, informationalResponseStrategy: .forward)))
            try pipeline.addHandler(HTTPPluginOutboundResponse(exchange: self))
            return loop.makeSucceededVoidFuture()
        } catch { return loop.makeFailedFuture(error) }
    }

    func handshakeCompleted() {
        guard !finished else { return }
        authorizationTask = Task {
            let allowed = await isAuthorized()
            loop.execute {
                guard !self.finished else { return }
                // `allowed` was decided off the loop and may be stale by now; the consent is read where the bytes leave.
                guard allowed, self.consent(), let channel = self.channel, channel.isActive else { self.finish(.rejected); return }
                var headers = HTTPHeaders()
                headers.add(name: "host", value: self.request.host)
                headers.add(name: "connection", value: "close")
                if self.limits.isFetch {
                    headers.add(name: "accept-encoding", value: "identity")
                }
                let method: HTTPMethod = self.request.method == "POST" ? .POST : self.request.method == "PUT" ? .PUT : .GET
                let body = self.request.jsonBody
                // Single framing builder: host owns Host/Content-Length/Content-Type; GET stays byte-identical.
                if method != .GET {
                    headers.add(name: "content-length", value: String(body?.count ?? 0))
                    if body != nil {
                        headers.add(name: "content-type", value: "application/json")
                    }
                }
                for (name, value) in self.request.headers.sorted(by: { $0.key < $1.key }) {
                    if body != nil, name == "content-type" {
                        continue
                    }
                    if self.limits.isFetch, name == "accept-encoding" {
                        continue
                    }
                    headers.add(name: name, value: value)
                }
                let head = HTTPRequestHead(version: .http1_1, method: method, uri: self.request.path, headers: headers)
                channel.write(HTTPClientRequestPart.head(head), promise: nil)
                if let body {
                    channel.write(HTTPClientRequestPart.body(.byteBuffer(ByteBuffer(bytes: body))), promise: nil)
                }
                channel.writeAndFlush(HTTPClientRequestPart.end(nil)).whenFailure { _ in self.finish(.failed) }
            }
        }
    }

    func finish(_ outcome: HTTPPluginOutboundOutcome) {
        loop.preconditionInEventLoop()
        guard !finished else { return }
        finished = true
        authorizationTask?.cancel()
        authorizationTask = nil
        if let channel {
            self.channel = nil
            let closed = loop.makePromise(of: Void.self)
            // Close below TLS: its graceful close-notify timeout must not extend the
            // total operation deadline or keep a cancelled socket/dispatcher slot alive.
            if let tls = try? channel.pipeline.syncOperations.context(handlerType: NIOSSLClientHandler.self) {
                tls.close(promise: closed)
            } else {
                channel.close(promise: closed)
            }
            closed.futureResult.whenComplete { _ in self.promise.succeed(outcome) }
        } else {
            promise.succeed(outcome)
        }
    }
}

/// Counts decrypted HTTP wire bytes before decoding, including headers and chunk framing.
private final class HTTPPluginOutboundWireLimit: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let exchange: HTTPPluginOutboundExchange
    private var received = 0
    init(exchange: HTTPPluginOutboundExchange) {
        self.exchange = exchange
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let size = unwrapInboundIn(data).readableBytes
        guard size <= exchange.limits.wireBytes - received else { exchange.finish(.tooLarge); return }
        received += size
        context.fireChannelRead(data)
    }
}

private final class HTTPPluginOutboundResponse: ChannelInboundHandler {
    typealias InboundIn = HTTPClientResponsePart
    private let exchange: HTTPPluginOutboundExchange
    private var status: Int?
    init(exchange: HTTPPluginOutboundExchange) {
        self.exchange = exchange
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if case .handshakeCompleted = event as? TLSUserEvent {
            exchange.handshakeCompleted()
        }
        context.fireUserInboundEventTriggered(event)
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
            case let .head(head):
                let code = Int(head.status.code)
                if code == 101 {
                    exchange.finish(.failed)
                } else if code >= 200 {
                    if exchange.limits.isFetch, !Self.isAcceptableFetchHead(head) {
                        exchange.finish(.failed); return
                    }
                    status = code
                }
            case let .body(buffer):
                // Legacy mode never retains or returns secondary response data.
                if exchange.limits.isFetch, status != nil, !exchange.append(buffer) {
                    exchange.finish(.tooLarge)
                }
            case .end:
                if let status {
                    if exchange.limits.isFetch, !exchange.collectedIsUTF8 {
                        exchange.finish(.failed); return
                    }
                    exchange.finish(.response(status))
                }
        }
    }

    /// Identity content only; chunked is the sole transfer coding and never combines with Content-Length.
    /// NIO's decoder already rejects malformed chunking and conflicting Content-Length values.
    private static func isAcceptableFetchHead(_ head: HTTPResponseHead) -> Bool {
        guard head.headers[canonicalForm: "content-encoding"].allSatisfy({ $0.lowercased() == "identity" }) else { return false }
        let transfer = head.headers[canonicalForm: "transfer-encoding"].map { $0.lowercased() }
        guard transfer.isEmpty || transfer == ["chunked"] else { return false }
        return transfer.isEmpty || head.headers[canonicalForm: "content-length"].isEmpty
    }

    func channelInactive(context: ChannelHandlerContext) {
        exchange.finish(.failed)
        context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        exchange.finish(.failed)
    }
}
