//
//  HTTPPluginLiveHandlers.swift
//  InterceptorTests
//
//  The channel handlers of the live tests, and their TLS fixture.
//

import AutomationCore
import Foundation
import NIOCore
import NIOHTTP1

/// Keeps its socket open after a delayed rejection, isolating the test client's deadline ownership.
final class DelayedCONNECTRejection: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private var bytes = Data()
    private var rejection: Scheduled<Void>?

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        bytes.append(contentsOf: unwrapInboundIn(data).readableBytesView)
        guard rejection == nil, bytes.range(of: Data("\r\n\r\n".utf8)) != nil else { return }
        let channel = context.channel
        rejection = context.eventLoop.scheduleTask(in: .milliseconds(100)) {
            var response = channel.allocator.buffer(capacity: 64)
            response.writeString("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n")
            channel.writeAndFlush(response, promise: nil)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        rejection?.cancel()
        context.fireChannelInactive()
    }
}

/// State below is confined to the channel event loop. No handler blocks a loop on a Swift task.
final class ConnectReply: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = ByteBuffer
    init(loop: EventLoop) {
        promise = loop.makePromise(of: Void.self)
    }

    private let promise: EventLoopPromise<Void>
    var result: EventLoopFuture<Void> {
        promise.futureResult
    }

    private var bytes = Data()
    private var finished = false
    private(set) var didReceiveOK = false
    private(set) var statusCode: Int?
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        bytes.append(contentsOf: unwrapInboundIn(data).readableBytesView)
        guard !finished, bytes.range(of: Data("\r\n\r\n".utf8)) != nil else { return }
        let statusLine = String(decoding: bytes, as: UTF8.self).components(separatedBy: "\r\n")[0]
        let fields = statusLine.split(separator: " ")
        if fields.count >= 2, fields[0] == "HTTP/1.1" {
            statusCode = Int(fields[1])
        }
        didReceiveOK = statusCode == 200
        finished = true
        if didReceiveOK {
            promise.succeed(())
        } else {
            promise.fail(WireFailure.invalidCONNECT)
        }
    }

    func fail(_ error: Error) {
        guard !finished else { return }
        finished = true
        promise.fail(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(WireFailure.closed); context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error); context.close(promise: nil)
    }
}

final class ResponseCollector: ChannelInboundHandler, RemovableChannelHandler, @unchecked Sendable {
    typealias InboundIn = HTTPClientResponsePart
    init(loop: EventLoop, expectsContinue: Bool) {
        promise = loop.makePromise(of: WireResponse.self)
        continuePromise = expectsContinue ? loop.makePromise(of: Void.self) : nil
        continued = continuePromise?.futureResult
    }

    let continued: EventLoopFuture<Void>?
    private var continuePromise: EventLoopPromise<Void>?
    private var informationalStatuses: [Int] = []

    private let promise: EventLoopPromise<WireResponse>
    var result: EventLoopFuture<WireResponse> {
        promise.futureResult
    }

    private var status: Int?
    private var body = Data()
    private var finished = false
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard !finished else { return }
        switch unwrapInboundIn(data) {
            case let .head(head):
                let code = Int(head.status.code)
                if (100 ..< 200).contains(code) {
                    informationalStatuses.append(code)
                    if code == 100 {
                        finishContinue(.success(()))
                    }
                } else {
                    finishContinue(.failure(WireFailure.invalidResponse))
                    status = code
                }
            case let .body(buffer): body.append(contentsOf: buffer.readableBytesView)
            case .end:
                finished = true
                if let status {
                    promise.succeed(WireResponse(status: status, body: body, informationalStatuses: informationalStatuses))
                } else {
                    promise.fail(WireFailure.invalidResponse)
                }
        }
    }

    private func finishContinue(_ result: Result<Void, Error>) {
        continuePromise?.completeWith(result)
        continuePromise = nil
    }

    func fail(_ error: Error) {
        finishContinue(.failure(error))
        guard !finished else { return }
        finished = true
        promise.fail(error)
    }

    func channelInactive(context: ChannelHandlerContext) {
        fail(WireFailure.closed); context.fireChannelInactive()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        fail(error); context.close(promise: nil)
    }
}

final class OriginHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = HTTPServerRequestPart
    typealias OutboundOut = HTTPServerResponsePart
    init(requests: LiveLocked<[OriginRequest]>) {
        self.requests = requests
    }

    private let requests: LiveLocked<[OriginRequest]>
    private var head: HTTPRequestHead?
    private var body = Data()
    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        switch unwrapInboundIn(data) {
            case let .head(head):
                self.head = head
                body = Data()
                if head.headers.first(name: "expect") == "100-continue" {
                    context.writeAndFlush(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .continue))), promise: nil)
                }
            case let .body(buffer): body.append(contentsOf: buffer.readableBytesView)
            case .end:
                let receivedHeaders = Dictionary(head?.headers.map { ($0.name.lowercased(), $0.value) } ?? [], uniquingKeysWith: { first, _ in first })
                requests.update { $0.append(OriginRequest(hostHeader: head?.headers.first(name: "host"), body: body,
                                                          method: head?.method.rawValue ?? "", path: head?.uri ?? "", headers: receivedHeaders)) }
                do {
                    if head?.headers.first(name: "expect") == "100-continue" {
                        context.write(wrapOutboundOut(.head(HTTPResponseHead(version: .http1_1, status: .init(statusCode: 103)))), promise: nil)
                    }
                    let response: Data
                    var status = HTTPResponseStatus.ok
                    if head?.uri == "/auth/credentials" {
                        response = Data(#"{"accessToken":"interceptor-test-token"}"#.utf8)
                    } else if head?.uri == "/auth/bearer" || head?.uri == "/auth/cookie" {
                        let valid = head?.uri == "/auth/bearer"
                            ? receivedHeaders["authorization"] == "Bearer interceptor-test-token"
                            : receivedHeaders["cookie"] == "fixture_session=dummy-session-not-a-secret"
                        status = valid ? .ok : .unauthorized
                        response = Data((valid ? #"{"authenticated":true}"# : #"{"authenticated":false}"#).utf8)
                    } else if head?.uri == "/auth/credentials-unmatched" {
                        response = Data(#"{"accessToken":"unmatched"}"#.utf8)
                    } else if head?.uri == "/large-json" {
                        response = body
                    } else {
                        let parsedRequest = try JSONValue(parsing: body)
                        response = try JSONValue.object(["maintenance": .bool(false), "originLimit": parsedRequest.objectValue?["limit"] ?? .null]).data()
                    }
                    let chunked = head?.uri == "/large-json" && head?.headers.first(name: "transfer-encoding") == "chunked"
                    var headers = HTTPHeaders([("Content-Type", "application/json")])
                    if head?.uri == "/auth/credentials" {
                        headers.add(name: "Set-Cookie", value: "fixture_session=dummy-session-not-a-secret; Path=/; Secure; HttpOnly; SameSite=Lax")
                    }
                    headers.add(name: chunked ? "Transfer-Encoding" : "Content-Length", value: chunked ? "chunked" : String(response.count))
                    let head = HTTPResponseHead(version: .http1_1, status: status, headers: headers)
                    context.write(wrapOutboundOut(.head(head)), promise: nil)
                    let parts = chunked ? [response.prefix(response.count / 2), response.dropFirst(response.count / 2)] : [response]
                    for part in parts {
                        var buffer = context.channel.allocator.buffer(capacity: part.count)
                        buffer.writeBytes(part)
                        context.write(wrapOutboundOut(.body(.byteBuffer(buffer))), promise: nil)
                    }
                    context.writeAndFlush(wrapOutboundOut(.end(nil)), promise: nil)
                } catch { context.close(promise: nil) }
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }
}

/// Public test-only key, self-signed for api.example.com, never used outside loopback fixtures.
enum TestTLS {
    static let certificate = """
    -----BEGIN CERTIFICATE-----
    MIIDgzCCAmugAwIBAgIUNKiHQpPM7aRky9itsMcKhvV7VKkwDQYJKoZIhvcNAQEL
    BQAwQzEYMBYGA1UEAwwPYXBpLmV4YW1wbGUuY29tMScwJQYDVQQKDB5JbnRlcmNl
    cHRvciBMb29wYmFjayBUZXN0IE9ubHkwHhcNMjYxMDE5MTMxNTUwWhcNMzYxMDE2
    MTMxNTUwWjBDMRgwFgYDVQQDDA9hcGkuZXhhbXBsZS5jb20xJzAlBgNVBAoMHklu
    dGVyY2VwdG9yIExvb3BiYWNrIFRlc3QgT25seTCCASIwDQYJKoZIhvcNAQEBBQAD
    ggEPADCCAQoCggEBAM29d9Qhl0/A56Eo1G+HKKvNaDHHrGb2i+ybT7MFAiZ74j4P
    RsSLjwETkb4UM70PnsF43n5J0SeFAuYk1cY9S6We1Z4qB3BoCn6w27lfn74OR7Gg
    bJ0rORt6P0INr1iHxqJbSJknPgxPNBUYN9dLJ8QtFUOZOIa3awVL49ZV/yGWX4uY
    uHqi/vPuWxz35st9x9Sq3NiEN8nnBhf/t395vcuvO9ce174LHAYJa27WwdlxQ2ab
    ZsXb8yA3wNbwKfcm1DP210eDo7Jrpbr7nYAnEOeEKsEvTHqwOFlxZkctOaEz0Q+C
    CPhPPLk6V7WyBKYkbGYakguJ0FZOuAoiHLUNFtUCAwEAAaNvMG0wHQYDVR0OBBYE
    FOs+GssVXg7sCD5peI/4xO/rmXfZMB8GA1UdIwQYMBaAFOs+GssVXg7sCD5peI/4
    xO/rmXfZMBoGA1UdEQQTMBGCD2FwaS5leGFtcGxlLmNvbTAPBgNVHRMBAf8EBTAD
    AQH/MA0GCSqGSIb3DQEBCwUAA4IBAQAy/HBsxvwfo6yRpjHof4fTN8w1nDAnigba
    pX4xM+Dhb9DL5ggIQ76w1R2cpYy8nydm/uF1XzeytQXVOhCEHp3bYhhP/HOvlteK
    yS1ksMyW3WtIT2h0ofqdTCzqodYcABjRaqgph0S4Jmj7YTxEKnUDRDveHAhBWHyZ
    CoAo5tdyC/AvKamgczt6UGe0oTnxYIsSp1TrwqS0e1s52GcsSJ0jRBULfSMCvtWD
    nf+D72dmj9VHk89mY0zF70T5yeACRvIicHjPr3bADCFr7ISmp1kWYYdX9CkZgIvZ
    jeeb/JBKiUhCUsmkYbuwrlkaO1qzKHO48qwxjuiujDlvUeapreJr
    -----END CERTIFICATE-----
    """
    static let privateKey = """
    -----BEGIN PRIVATE KEY-----
    MIIEvwIBADANBgkqhkiG9w0BAQEFAASCBKkwggSlAgEAAoIBAQDNvXfUIZdPwOeh
    KNRvhyirzWgxx6xm9ovsm0+zBQIme+I+D0bEi48BE5G+FDO9D57BeN5+SdEnhQLm
    JNXGPUulntWeKgdwaAp+sNu5X5++DkexoGydKzkbej9CDa9Yh8aiW0iZJz4MTzQV
    GDfXSyfELRVDmTiGt2sFS+PWVf8hll+LmLh6ov7z7lsc9+bLfcfUqtzYhDfJ5wYX
    /7d/eb3LrzvXHte+CxwGCWtu1sHZcUNmm2bF2/MgN8DW8Cn3JtQz9tdHg6Oya6W6
    +52AJxDnhCrBL0x6sDhZcWZHLTmhM9EPggj4Tzy5Ole1sgSmJGxmGpILidBWTrgK
    Ihy1DRbVAgMBAAECggEAEff9RWkVo229DSwMU1B7pd2ci9R2yZtSbZZdWv/eyAIQ
    qJjoj/WCxnZK4U4EYsiNdgC0QrvE6Tp9t7n52oSzkA7gqB3fMafa9GVGTqXIxTs1
    ppBufzktYkMsz5XZ/aJshihXNw3gjNSrpZ5mEIb/PYWU30C8WU+427XDSI7ENJua
    oDr9hWyXaAM7E56Rz5vtiHexnbIhqgSeH3EBMycs8HaR+15rGdn9OovxEXkjNOo6
    /yu0CVstQtBK5HuENTC994auPbOqF4FuTGhPSAvtLw/BJ9Z00dfm/tCulNSEQMMe
    7T1R3Kf3cyM3LrZe4fd//jMpZYiH6vybBs3BIwEi1QKBgQD+WodpITcU+km5tO7F
    jozRr1UPwjAbzO43R1D/Tmsb+gfjpyxpxayCV5in5ijeDJqJoYIKWxeSMjz42ywM
    VH2muumdk1KO+oBVoFSjTGkiN6QklOV47saJ0kWtxH5Zh5Yda4/eV+mXznLfrvfo
    PdIE9XNN30H2L6SdK8dcr+wljwKBgQDPEmKa8Zl/Mn8cWH72XXfo87cn6pJJ3rBm
    XpT7io3WGfO70hO4WsVHETj9itEe/NGTxWPIseXi4CcOAcJHKamiv8UBC93vu1Sr
    DmWn/VZh6NKIvHJ6swPvFF/xQx1jckyJ7mBJAVV5xSvIaQSWkI7JC2oplXgr2/w2
    JEwQm7vzWwKBgQCAnGHv5J2ne88fmb9KIYRO2msWZshQplSlmuf30D0Ujl7C29r3
    OL67wXMtIpHzhUf247WPavQGNmTiKGCjc219ivFpff620S9nHITvdUmLxbq3zJoj
    hgjZ03rsHHkO6CIdii/a63TwD7HCLQSpZ+j0HPBKpeMCiqCf4G0UDthHPQKBgQCE
    bqO1qLKc0PTOciKw+dJIoCYRV0o8CDoVHoR144UW2v4wrwiBrTviWbdzICbihJqc
    wW8x2eTGlskjgih4TsL5HWCnbKmCOvLJe6m0KKfocnjDjpJAuuDXNNavfFb9VQpy
    ZIwb5Mh/2oRH5jJTARzwo2ZANiHnGwhQsCIdtRwdZQKBgQCxevArEXntCOf+TXK1
    4WubQ4J0ITal3qfHAyaUR/MQnJn2XZdWH7X75TpywseBj/E/H4jtPRQy3ee/KIZe
    1Faz/Wv5sKLBUvERWvCOnR5+NZgGc5+Jq9LmpGjhMHb89D9KfAPqCpWBTdbwuS5L
    8dGM84PBndNFgTq8i6d/JHx1qQ==
    -----END PRIVATE KEY-----
    """
}
