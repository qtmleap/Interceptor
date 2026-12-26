import AutomationCore
import Foundation
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOTLS

/// State and channel ownership live on one NIO event loop. The task's cancellation
/// closes even a connecting/handshaking channel before its caller releases a slot.
final class HTTPPluginOutboundExchange: @unchecked Sendable {
    let loop: EventLoop
    private let request: HTTPPluginOutboundRequest
    let limits: HTTPPluginExchangeLimits
    private let permit: HTTPPluginSendPermit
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
        permit = HTTPPluginSendPermit { consent() && request.isPermitted() }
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
            // Before the hop: a write already queued on the loop runs ahead of `finish`.
            self.permit.cancel()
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
                guard allowed, let channel = self.channel, channel.isActive else { self.finish(.rejected); return }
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
                // `allowed` was decided off the loop and may be stale by now. Consent, revocation and cancellation are
                // read here, right before the first byte.
                guard self.permit.allowsWrite else { self.finish(self.permit.wasCancelled ? .cancelled : .rejected); return }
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
