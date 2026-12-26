import AutomationCore
import Foundation
import NIOCore
import NIOPosix
import NIOSSL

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

struct HTTPPluginExchangeResult: Sendable {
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
