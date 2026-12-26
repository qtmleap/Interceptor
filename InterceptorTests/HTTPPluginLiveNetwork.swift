//
//  HTTPPluginLiveNetwork.swift
//  InterceptorTests
//
//  The loopback origin, the production proxy and the TLS client of the live tests.
//

import AutomationCore
import Foundation
@testable import Interceptor
@testable import Mudmouth
import MudmouthHTTPHooks
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import XCTest

final class LiveNetwork: @unchecked Sendable {
    init(processor: WitnessingProcessor, consent: LiveLocked<Bool>) {
        self.processor = processor
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 2)
        self.group = group
        proxy = LocalHTTPProxy(group: group, isConsentGranted: { consent.value })
    }

    let processor: WitnessingProcessor
    /// Read when the proxy starts.
    var hooks = HTTPHookConfiguration()
    let originRequests = LiveLocked<[OriginRequest]>([])
    let originConnections = LiveLocked<[Channel]>([])
    let destinations = LiveLocked<[LiveDestination]>([])
    private let group: MultiThreadedEventLoopGroup
    private let ownedChannels = LiveLocked<[Channel]>([])
    private let proxy: LocalHTTPProxy
    private var listener: Channel?
    private var clientContext: NIOSSLContext?
    private var serverContext: NIOSSLContext?
    private var upstream: HTTPProxyUpstream?
    private var originPort: Int?

    func directOutboundTransport() throws -> HTTPPluginDirectTransport {
        let port = try XCTUnwrap(originPort), context = try XCTUnwrap(clientContext)
        return HTTPPluginDirectTransport(testingResolver: { _ in try SocketAddress(ipAddress: "127.0.0.1", port: port) }, testingTLSContext: context)
    }

    func start() async throws {
        let certificates = try NIOSSLCertificate.fromPEMBytes(Array(TestTLS.certificate.utf8))
        let key = try NIOSSLPrivateKey(bytes: Array(TestTLS.privateKey.utf8), format: .pem)
        let serverConfiguration = TLSConfiguration.makeServerConfiguration(
            certificateChain: certificates.map { .certificate($0) }, privateKey: .privateKey(key),
        )
        let serverContext = try NIOSSLContext(configuration: serverConfiguration)
        self.serverContext = serverContext
        var clientConfiguration = TLSConfiguration.makeClientConfiguration()
        clientConfiguration.trustRoots = .certificates(certificates)
        // Full hostname verification proves upstream TLS keeps the CONNECT authority despite
        // the injected loopback socket address and a hostile decrypted Host header.
        clientConfiguration.certificateVerification = .fullVerification
        clientContext = try NIOSSLContext(configuration: clientConfiguration)
        let owned = ownedChannels, requests = originRequests, originConnections = originConnections
        let origin = try await ServerBootstrap(group: group)
            .serverChannelOption(ChannelOptions.socket(SOL_SOCKET, SO_REUSEADDR), value: 1)
            .childChannelInitializer { channel in
                owned.update { $0.append(channel) }
                originConnections.update { $0.append(channel) }
                return channel.pipeline.addHandler(NIOSSLServerHandler(context: serverContext))
                    .flatMap { channel.pipeline.configureHTTPServerPipeline() }
                    .flatMap { channel.pipeline.addHandler(OriginHandler(requests: requests)) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        ownedChannels.update { $0.append(origin) }
        let originPort = try XCTUnwrap(origin.localAddress?.port)
        self.originPort = originPort
        let destinations = destinations
        let upstream = HTTPProxyUpstream(address: { host, port in
            destinations.update { $0.append(LiveDestination(host: host, port: port)) }
            return try SocketAddress(ipAddress: "127.0.0.1", port: originPort)
        }, tlsConfiguration: clientConfiguration)
        self.upstream = upstream
        listener = try await proxy.start(port: 0, allowedHosts: ["api.example.com"], serverContext: serverContext,
                                         processor: processor, upstream: upstream, hooks: hooks)
    }

    func restartProxy() async throws {
        let old = try XCTUnwrap(listener)
        await proxy.stop()
        XCTAssertFalse(old.isActive, "the previous ephemeral listener must close before restart")
        listener = try await proxy.start(port: 0, allowedHosts: ["api.example.com"], serverContext: XCTUnwrap(serverContext),
                                         processor: processor, upstream: XCTUnwrap(upstream))
    }

    func rawClient() async throws -> Channel {
        let port = try XCTUnwrap(listener?.localAddress?.port)
        let channel = try await ClientBootstrap(group: group).connectTimeout(.seconds(5)).connect(host: "127.0.0.1", port: port).get()
        ownedChannels.update { $0.append(channel) }
        return channel
    }

    func delayedRejectionClient() async throws -> Channel {
        let owned = ownedChannels
        let server = try await ServerBootstrap(group: group)
            .childChannelInitializer { channel in
                owned.update { $0.append(channel) }
                return channel.pipeline.addHandler(DelayedCONNECTRejection())
            }
            .bind(host: "127.0.0.1", port: 0).get()
        ownedChannels.update { $0.append(server) }
        let port = try XCTUnwrap(server.localAddress?.port)
        let client = try await ClientBootstrap(group: group).connectTimeout(.seconds(5)).connect(host: "127.0.0.1", port: port).get()
        ownedChannels.update { $0.append(client) }
        return client
    }

    var listenerIsActive: Bool {
        listener?.isActive == true
    }

    func stopProxy() async {
        await proxy.stop()
    }

    func duplicateStartWithoutProcessor() async throws -> Channel {
        try await proxy.start(
            port: 0,
            allowedHosts: ["api.example.com"],
            serverContext: XCTUnwrap(serverContext),
            processor: nil,
            upstream: XCTUnwrap(upstream),
        )
    }

    func connectWithoutTLS() async throws -> Channel {
        let client = try await rawClient()
        let reader = ConnectReply(loop: client.eventLoop)
        try await client.pipeline.addHandler(reader).get()
        let timeout = client.eventLoop.scheduleTask(in: .seconds(5)) {
            reader.fail(WireFailure.timeout)
            client.close(promise: nil)
        }
        defer { timeout.cancel() }
        var preface = client.allocator.buffer(capacity: 128)
        preface.writeString("CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443\r\n\r\n")
        try await client.writeAndFlush(preface).get()
        try await reader.result.get()
        try await client.setOption(ChannelOptions.autoRead, value: false).get()
        return client
    }

    func roundTrip(path: String, hostHeader: String = "api.example.com", body: Data = Data(#"{"limit":20}"#.utf8),
                   chunked: Bool = false, method: HTTPMethod = .POST) async throws -> WireResponse
    {
        let client = try await tlsClient()
        return try await request(path: path, hostHeader: hostHeader, client: client, body: body, chunked: chunked, method: method)
    }

    /// Sends `path` with `following` behind it in the same write. The proxy stops reading while a phase is pending, so
    /// only what it read together with a request can queue up behind it.
    func roundTrip(path: String, pipelining following: String) async throws -> WireResponse {
        let client = try await tlsClient()
        return try await request(path: path, client: client, following: following)
    }

    func expectContinueThenEligible(path: String) async throws -> [WireResponse] {
        let client = try await tlsClient()
        let first = try await request(path: path, client: client, expectsContinue: true)
        let second = try await request(path: path, client: client)
        return [first, second]
    }

    private func tlsClient() async throws -> Channel {
        let client = try await rawClient()
        // Retain this channel until test cleanup so its observational response leave can finish.
        let connect = ConnectReply(loop: client.eventLoop)
        try await client.pipeline.addHandler(connect).get()
        let connected = connect.result
        let connectTimeout = client.eventLoop.scheduleTask(in: .seconds(5)) {
            connect.fail(WireFailure.timeout)
            client.close(promise: nil)
        }
        defer { connectTimeout.cancel() }
        var preface = client.allocator.buffer(capacity: 128)
        preface.writeString("CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com:443\r\n\r\n")
        try await client.writeAndFlush(preface).get()
        _ = try await connected.get()
        connectTimeout.cancel()
        try await client.pipeline.removeHandler(connect).get()
        let tls = try NIOSSLClientHandler(context: XCTUnwrap(clientContext), serverHostname: "api.example.com")
        try await client.pipeline.addHandler(tls).get()
        try await client.pipeline.addHandler(HTTPRequestEncoder()).get()
        try await client.pipeline.addHandler(ByteToMessageHandler(
            HTTPResponseDecoder(leftOverBytesStrategy: .forwardBytes, informationalResponseStrategy: .forward),
        )).get()
        return client
    }

    private func request(
        path: String, hostHeader: String = "api.example.com", client: Channel, expectsContinue: Bool = false,
        body: Data = Data(#"{"limit":20}"#.utf8), chunked: Bool = false, method: HTTPMethod = .POST, following: String? = nil,
    ) async throws -> WireResponse {
        let response = ResponseCollector(loop: client.eventLoop, expectsContinue: expectsContinue)
        try await client.pipeline.addHandler(response).get()
        let completed = response.result
        let responseTimeout = client.eventLoop.scheduleTask(in: .seconds(5)) {
            response.fail(WireFailure.timeout)
            client.close(promise: nil)
        }
        defer { responseTimeout.cancel() }
        var headers = HTTPHeaders([("Host", hostHeader), ("Content-Type", "application/json")])
        headers.add(name: chunked ? "Transfer-Encoding" : "Content-Length", value: chunked ? "chunked" : String(body.count))
        if expectsContinue {
            headers.add(name: "Expect", value: "100-continue")
        }
        let head = HTTPRequestHead(version: .http1_1, method: method, uri: path, headers: headers)
        if let continued = response.continued {
            try await client.writeAndFlush(HTTPClientRequestPart.head(head)).get()
            // A real client does not send its body until 100 crosses both TLS legs.
            try await continued.get()
        } else {
            client.write(HTTPClientRequestPart.head(head), promise: nil)
        }
        let parts = chunked ? [body.prefix(body.count / 2), body.dropFirst(body.count / 2)] : [body]
        for part in parts {
            var buffer = client.allocator.buffer(capacity: part.count)
            buffer.writeBytes(part)
            client.write(HTTPClientRequestPart.body(.byteBuffer(buffer)), promise: nil)
        }
        var written = client.write(HTTPClientRequestPart.end(nil))
        if let following {
            var next = head
            next.uri = following
            client.write(HTTPClientRequestPart.head(next), promise: nil)
            client.write(HTTPClientRequestPart.body(.byteBuffer(ByteBuffer(bytes: body))), promise: nil)
            written = client.write(HTTPClientRequestPart.end(nil))
        }
        client.flush()
        try await written.get()
        let result = try await completed.get()
        try await client.pipeline.removeHandler(response).get()
        return result
    }

    func waitForSuccessfulPhases(_ count: Int) async -> Bool {
        for _ in 0 ..< 100 {
            if processor.records.value.filter({ $0.error == nil }).count >= count {
                return true
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    func stop() async {
        await proxy.stop()
        let closing = ownedChannels.value.map { $0.close() }
        for future in closing {
            try? await future.get()
        }
        await withCheckedContinuation { continuation in
            group.shutdownGracefully { error in
                if let error {
                    XCTFail("owned NIO group failed to shut down: \(error)")
                }
                continuation.resume()
            }
        }
    }
}
