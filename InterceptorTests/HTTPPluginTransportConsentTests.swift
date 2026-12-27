//
//  HTTPPluginTransportConsentTests.swift
//  InterceptorTests
//
//  The consent, the permit and the cancellation are read once more on the transport's event loop, where the request
//  bytes leave.
//

@testable import Interceptor
@testable import Mudmouth
import NIOCore
import NIOPosix
import NIOSSL
import os
import X509
import XCTest

final class HTTPPluginTransportConsentTests: XCTestCase, @unchecked Sendable {
    /// Counts the application bytes TLS decrypts, and answers a complete request head.
    private final class Origin: ChannelInboundHandler, Sendable {
        typealias InboundIn = ByteBuffer
        let received = OSAllocatedUnfairLock(initialState: 0)
        let accepted = OSAllocatedUnfairLock<Channel?>(initialState: nil)

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            let buffer = unwrapInboundIn(data)
            received.withLock { $0 += buffer.readableBytes }
            guard String(buffer: buffer).hasSuffix("\r\n\r\n") else { return }
            let reply = ByteBuffer(string: "HTTP/1.1 200 OK\r\ncontent-length: 0\r\nconnection: close\r\n\r\n")
            context.writeAndFlush(NIOAny(reply), promise: nil)
        }
    }

    /// Holds the event loop inside the consent check, after the asynchronous authorization and before the first byte.
    final class LoopPause: Sendable {
        let reached = XCTestExpectation(description: "about to write")
        private let resumed = DispatchSemaphore(value: 0)
        private let isArmed = OSAllocatedUnfairLock(initialState: true)

        func hold() {
            guard isArmed.withLock({ armed in
                defer { armed = false }
                return armed
            }) else { return }
            reached.fulfill()
            // Bounded, so that a failure cannot hang.
            _ = resumed.wait(timeout: .now() + 10)
        }

        func release() {
            resumed.signal()
        }
    }

    /// Runs `body` with a transport whose DNS and trust roots lead to a loopback origin, then returns what that received.
    func received(host: String = "api.example.com", _ body: (HTTPPluginDirectTransport) async throws -> Void) async throws -> Int {
        let key = Certificate.PrivateKey.default
        let authority = try CAIdentity(privateKey: key, certificate: Certificate(key))
        let site = try Mudmouth.siteKeyPair(hosts: [host], issuer: authority)
        let server = try NIOSSLContext(configuration: .makeServerConfiguration(
            certificateChain: [.certificate(NIOSSLCertificate(bytes: site.certificate.derBytes, format: .der))],
            privateKey: .privateKey(NIOSSLPrivateKey(bytes: site.privateKey.derBytes, format: .der)),
        ))
        var client = TLSConfiguration.makeClientConfiguration()
        client.trustRoots = try .certificates([NIOSSLCertificate(bytes: authority.certificate.derBytes, format: .der)])

        let origin = Origin()
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        let listener = try await ServerBootstrap(group: group).childChannelInitializer { channel in
            origin.accepted.withLock { $0 = channel }
            return channel.eventLoop.makeCompletedFuture {
                try channel.pipeline.syncOperations.addHandlers([NIOSSLServerHandler(context: server), origin])
            }
        }.bind(host: "127.0.0.1", port: 0).get()
        let port = try XCTUnwrap(listener.localAddress?.port)
        try await body(HTTPPluginDirectTransport(
            testingResolver: { _ in try SocketAddress(ipAddress: "127.0.0.1", port: port) },
            testingTLSContext: NIOSSLContext(configuration: client),
        ))
        // Everything the client wrote has arrived once its connection is closed.
        try await XCTUnwrap(origin.accepted.withLock { $0 }).closeFuture.get()
        try await listener.close().get()
        try await group.shutdownGracefully()
        return origin.received.withLock { $0 }
    }

    private let request = HTTPPluginOutboundRequest(host: "api.example.com", path: "/", headers: ["authorization": "Bearer x"])

    func testAConsentedRequestIsWritten() async throws {
        let bytes = try await received { transport in
            let outcome = await transport.gated { true }.perform(request, isAuthorized: { true })
            XCTAssertEqual(outcome, .response(200))
        }
        XCTAssertGreaterThan(bytes, 0)
    }

    func testAConsentWithdrawnAfterTheLastAuthorizationStillKeepsTheRequestFromBeingWritten() async throws {
        let consent = OSAllocatedUnfairLock(initialState: true)
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let bytes = try await received { transport in
            let outcome = await transport.gated { consent.withLock { $0 } }.perform(request, isAuthorized: {
                // The third check follows the handshake. It approves, and the decision is stale by the time it arrives.
                let check = checks.withLock { $0 += 1; return $0 }
                if check == 3 { consent.withLock { $0 = false } }
                return true
            })
            XCTAssertEqual(outcome, .rejected)
        }
        XCTAssertEqual(checks.withLock { $0 }, 3)
        XCTAssertEqual(bytes, 0)
    }

    /// The cancellation is queued on the loop behind the write that is already running there.
    func testACancellationQueuedBehindTheWriteOfASendStillStopsIt() async throws {
        let pause = LoopPause()
        let bytes = try await received { transport in
            let gated = transport.gated { pause.hold(); return true }
            let request = request
            let send = Task { await gated.perform(request, isAuthorized: { true }) }
            await fulfillment(of: [pause.reached], timeout: 5)
            send.cancel()
            pause.release()
            let outcome = await send.value
            XCTAssertEqual(outcome, .cancelled)
        }
        XCTAssertEqual(bytes, 0)
    }

    func testACancellationQueuedBehindTheWriteOfAFetchStillStopsIt() async throws {
        let pause = LoopPause()
        let bytes = try await received { transport in
            let gated = transport.gated { pause.hold(); return true }
            let request = request
            let fetch = Task {
                await gated.fetch(request, timeoutMilliseconds: 5000, maxResponseBytes: 1024, isAuthorized: { true })
            }
            await fulfillment(of: [pause.reached], timeout: 5)
            fetch.cancel()
            pause.release()
            let outcome = await fetch.value
            XCTAssertEqual(outcome, .cancelled)
        }
        XCTAssertEqual(bytes, 0)
    }

    func testTheGateOfAProcessorClosesOnConsentWithdrawalAndShutdown() async throws {
        let directory = URL.temporaryDirectory.appending(path: "TransportGate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let (store, _) = try await AutomationFixtures.activationContext(packages: [], activationURL: directory.appending(path: "active.json"))
        let consent = OSAllocatedUnfairLock(initialState: true)
        let transport = GateRecordingTransport()
        let processor = try await HTTPPluginProcessor(store: store, snapshot: store.snapshot(),
                                                      hasCaptureConsent: { consent.withLock { $0 } }, outboundTransport: transport)
        let gate = try XCTUnwrap(transport.gate.withLock { $0 })

        XCTAssertTrue(gate())
        consent.withLock { $0 = false }
        XCTAssertFalse(gate())
        consent.withLock { $0 = true }
        processor.shutdown()
        XCTAssertFalse(gate())
    }
}

private final class GateRecordingTransport: HTTPPluginOutboundTransport {
    let gate = OSAllocatedUnfairLock<(@Sendable () -> Bool)?>(initialState: nil)

    func gated(by consent: @escaping @Sendable () -> Bool) -> any HTTPPluginOutboundTransport {
        gate.withLock { $0 = consent }
        return self
    }

    func perform(_: HTTPPluginOutboundRequest, isAuthorized _: @escaping @Sendable () async -> Bool) async -> HTTPPluginOutboundOutcome {
        .rejected
    }
}
