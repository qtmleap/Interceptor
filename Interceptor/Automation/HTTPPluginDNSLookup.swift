import dnssd
import Foundation
import NIOCore

/// A missing record can describe one address family while the other still has a result.
/// Keep that lookup alive until an eligible answer or the enclosing total deadline.
enum HTTPPluginDNSReplyDisposition: Equatable {
    case ignored, address, failed

    init(flags: DNSServiceFlags, error: DNSServiceErrorType) {
        if error == kDNSServiceErr_NoSuchRecord {
            self = .ignored
        } else if error != kDNSServiceErr_NoError {
            self = .failed
        } else {
            self = flags & DNSServiceFlags(kDNSServiceFlagsAdd) == 0 ? .ignored : .address
        }
    }
}

/// Resolves to the first answer `HTTPPluginPublicAddress` allows; disallowed ones are skipped.
///
/// Every mutable field is confined to this lookup's serial queue. Deallocation cancels
/// daemon callbacks, so cancellation never leaves a blocking resolver thread behind.
final class HTTPPluginDNSLookup: @unchecked Sendable {
    enum Failure: Error, Equatable { case failed, blockedDestination }

    private let host: String
    private let settleWindow: DispatchTimeInterval
    private let queue = DispatchQueue(label: "jp.qleap.interceptor.plugin-dns")
    private var reference: DNSServiceRef?
    private var continuation: CheckedContinuation<SocketAddress, Error>?
    private var result: Result<SocketAddress, Error>?
    private var hasBlockedAnswer = false

    /// A lookup never announces its last answer, so `settleWindow` is how long after a disallowed one an allowed one
    /// is still waited for.
    init(host: String, settleWindow: DispatchTimeInterval = .seconds(1)) {
        self.host = host
        self.settleWindow = settleWindow
    }

    /// Tests pass `answering` to stand in for the daemon. It runs on the lookup's queue and calls `received(literal:)`.
    func resolve(answering: (@Sendable (HTTPPluginDNSLookup) -> Void)? = nil) async throws -> SocketAddress {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { self.start(continuation, answering: answering) }
            }
        } onCancel: {
            self.queue.async { self.finish(.failure(CancellationError())) }
        }
    }

    private func start(_ continuation: CheckedContinuation<SocketAddress, Error>,
                       answering: (@Sendable (HTTPPluginDNSLookup) -> Void)?)
    {
        if let result {
            continuation.resume(with: result); return
        }
        self.continuation = continuation
        if let answering {
            answering(self); return
        }
        let error = host.withCString {
            DNSServiceGetAddrInfo(&reference, 0, 0, 0, $0, { _, flags, _, error, _, address, _, context in
                guard let context else { return }
                Unmanaged<HTTPPluginDNSLookup>.fromOpaque(context).takeUnretainedValue().received(flags: flags, error: error, address: address)
            }, Unmanaged.passUnretained(self).toOpaque())
        }
        guard error == kDNSServiceErr_NoError, let reference, DNSServiceSetDispatchQueue(reference, queue) == kDNSServiceErr_NoError
        else { finish(.failure(Failure.failed)); return }
    }

    private func received(flags: DNSServiceFlags, error: DNSServiceErrorType, address: UnsafePointer<sockaddr>?) {
        guard result == nil else { return }
        switch HTTPPluginDNSReplyDisposition(flags: flags, error: error) {
            case .ignored: return
            case .failed: finish(.failure(Failure.failed)); return
            case .address: break
        }
        guard let address,
              address.pointee.sa_family == sa_family_t(AF_INET) || address.pointee.sa_family == sa_family_t(AF_INET6)
        else { finish(.failure(Failure.failed)); return }
        var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0
        else { finish(.failure(Failure.failed)); return }
        received(literal: String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }

    /// One numeric answer. Only call it on the lookup's queue.
    func received(literal: String) {
        guard result == nil else { return }
        guard HTTPPluginPublicAddress.isAllowed(literal), let resolved = try? SocketAddress(ipAddress: literal, port: 443)
        else { return skipBlockedAnswer() }
        finish(.success(resolved))
    }

    /// The first one starts the window, which later answers do not extend.
    private func skipBlockedAnswer() {
        guard !hasBlockedAnswer else { return }
        hasBlockedAnswer = true
        queue.asyncAfter(deadline: .now() + settleWindow) { [weak self] in
            self?.finish(.failure(Failure.blockedDestination))
        }
    }

    private func finish(_ result: Result<SocketAddress, Error>) {
        guard self.result == nil else { return }
        self.result = result
        if let reference {
            DNSServiceRefDeallocate(reference); self.reference = nil
        }
        continuation?.resume(with: result)
        continuation = nil
    }
}
