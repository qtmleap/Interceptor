//
//  MockTokenStorage.swift
//  InterceptorTests
//
//  The token store the Tuberose tests inject.
//

import Foundation
@testable import Interceptor
import os

/// In-memory token store that counts every access and can fail for chosen hosts. The launch reads it off the main actor
/// while the tests change it there, so everything is behind a lock.
final class MockTokenStorage: TokenStorage, @unchecked Sendable {
    enum Failure: Error { case read, delete }

    private struct State {
        var local: [String: AccessToken] = [:]
        var legacy: [String: AccessToken] = [:]
        var readErrorHosts: Set<String> = []
        var deleteErrorHosts: Set<String> = []
        var onRead: (@Sendable (_ host: String) -> Void)?
        var readCount = 0
        var mainThreadReadCount = 0
        var legacyReadCount = 0
        var writeCount = 0
        var deleteCount = 0
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    private subscript<Value>(_ keyPath: WritableKeyPath<State, Value>) -> Value {
        get { state.withLockUnchecked { $0[keyPath: keyPath] } }
        set { state.withLockUnchecked { $0[keyPath: keyPath] = newValue } }
    }

    var local: [String: AccessToken] {
        get { self[\.local] }
        set { self[\.local] = newValue }
    }

    var legacy: [String: AccessToken] {
        get { self[\.legacy] }
        set { self[\.legacy] = newValue }
    }

    var readErrorHosts: Set<String> {
        get { self[\.readErrorHosts] }
        set { self[\.readErrorHosts] = newValue }
    }

    var deleteErrorHosts: Set<String> {
        get { self[\.deleteErrorHosts] }
        set { self[\.deleteErrorHosts] = newValue }
    }

    /// Called by every read of a local token, once what it returns is settled.
    var onRead: (@Sendable (_ host: String) -> Void)? {
        get { self[\.onRead] }
        set { self[\.onRead] = newValue }
    }

    var readCount: Int {
        self[\.readCount]
    }

    var mainThreadReadCount: Int {
        self[\.mainThreadReadCount]
    }

    var legacyReadCount: Int {
        self[\.legacyReadCount]
    }

    var writeCount: Int {
        self[\.writeCount]
    }

    var deleteCount: Int {
        self[\.deleteCount]
    }

    func token(forHost host: String) throws -> AccessToken? {
        let isMainThread = Thread.isMainThread
        let (result, onRead) = state.withLockUnchecked { state in
            state.readCount += 1
            if isMainThread { state.mainThreadReadCount += 1 }
            let result: Result<AccessToken?, any Error> = state.readErrorHosts.contains(host)
                ? .failure(Failure.read) : .success(state.local[host])
            return (result, state.onRead)
        }
        onRead?(host)
        return try result.get()
    }

    func legacyToken(forHost host: String) throws -> AccessToken? {
        state.withLockUnchecked {
            $0.legacyReadCount += 1
            return $0.legacy[host]
        }
    }

    func setToken(_ token: AccessToken, forHost host: String) throws {
        state.withLockUnchecked {
            $0.writeCount += 1
            $0.local[host] = token
        }
    }

    func deleteToken(forHost host: String) throws {
        try state.withLockUnchecked {
            $0.deleteCount += 1
            if $0.deleteErrorHosts.contains(host) { throw Failure.delete }
            $0.local[host] = nil
        }
    }
}
