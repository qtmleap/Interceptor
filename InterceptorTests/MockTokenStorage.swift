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
    enum Failure: Error { case read, write, delete }

    private struct State {
        var local: [String: AccessToken] = [:]
        var legacy: [String: AccessToken] = [:]
        var readErrorHosts: Set<String> = []
        var deleteErrorHosts: Set<String> = []
        var writeErrorHosts: Set<String> = []
        var onRead: (@Sendable (_ host: String) -> Void)?
        var onWrite: (@Sendable (_ host: String) -> Void)?
        var onDelete: (@Sendable (_ host: String) -> Void)?
        var readCount = 0
        var mainThreadAccessCount = 0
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

    var writeErrorHosts: Set<String> {
        get { self[\.writeErrorHosts] }
        set { self[\.writeErrorHosts] = newValue }
    }

    /// Called by every permitted write, before it takes effect.
    var onWrite: (@Sendable (_ host: String) -> Void)? {
        get { self[\.onWrite] }
        set { self[\.onWrite] = newValue }
    }

    /// Called by every read of a local token, once what it returns is settled.
    var onRead: (@Sendable (_ host: String) -> Void)? {
        get { self[\.onRead] }
        set { self[\.onRead] = newValue }
    }

    /// Called by every delete, before it takes effect.
    var onDelete: (@Sendable (_ host: String) -> Void)? {
        get { self[\.onDelete] }
        set { self[\.onDelete] = newValue }
    }

    var readCount: Int {
        self[\.readCount]
    }

    /// Calls of any of the four operations that were made on the main thread.
    var mainThreadAccessCount: Int {
        self[\.mainThreadAccessCount]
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

    private func noteThread() {
        guard Thread.isMainThread else { return }
        state.withLockUnchecked { $0.mainThreadAccessCount += 1 }
    }

    func token(forHost host: String) throws -> AccessToken? {
        noteThread()
        let (result, onRead) = state.withLockUnchecked { state in
            state.readCount += 1
            let result: Result<AccessToken?, any Error> = state.readErrorHosts.contains(host)
                ? .failure(Failure.read) : .success(state.local[host])
            return (result, state.onRead)
        }
        onRead?(host)
        return try result.get()
    }

    func legacyToken(forHost host: String) throws -> AccessToken? {
        noteThread()
        return state.withLockUnchecked {
            $0.legacyReadCount += 1
            return $0.legacy[host]
        }
    }

    func setToken(_ token: AccessToken, forHost host: String, shouldWrite: () -> Bool) throws -> Bool {
        noteThread()
        guard shouldWrite() else { return false }
        onWrite?(host)
        try state.withLockUnchecked {
            if $0.writeErrorHosts.contains(host) { throw Failure.write }
            $0.writeCount += 1
            $0.local[host] = token
        }
        return true
    }

    func deleteToken(forHost host: String) throws {
        noteThread()
        onDelete?(host)
        try state.withLockUnchecked {
            $0.deleteCount += 1
            if $0.deleteErrorHosts.contains(host) { throw Failure.delete }
            $0.local[host] = nil
        }
    }
}

/// The Keychain beneath a real `KeychainTokenStorage`, in memory, which records every change asked of it.
final class FakeTokenKeychainItems: TokenKeychainItems, @unchecked Sendable {
    enum Change: Equatable { case add, update, remove }

    private struct State {
        var local: [String: Data] = [:]
        var legacy: [String: Data] = [:]
        var changes: [Change] = []
        var onRead: (@Sendable (_ host: String) -> Void)?
    }

    private let state = OSAllocatedUnfairLock(uncheckedState: State())

    var changes: [Change] {
        state.withLockUnchecked { $0.changes }
    }

    /// Called by every read of this device's item, once what it returns is settled.
    var onRead: (@Sendable (_ host: String) -> Void)? {
        get { state.withLockUnchecked { $0.onRead } }
        set { state.withLockUnchecked { $0.onRead = newValue } }
    }

    /// Puts an item there without counting a change.
    func seed(_ token: AccessToken, forHost host: String, synchronized: Bool = false) throws {
        let data = try JSONEncoder().encode(token)
        state.withLockUnchecked {
            if synchronized { $0.legacy[host] = data } else { $0.local[host] = data }
        }
    }

    func data(forHost host: String, synchronized: Bool) throws -> Data? {
        let (data, onRead) = state.withLockUnchecked {
            synchronized ? ($0.legacy[host], nil) : ($0.local[host], $0.onRead)
        }
        onRead?(host)
        return data
    }

    func add(_ data: Data, forHost host: String) throws {
        state.withLockUnchecked {
            $0.changes.append(.add)
            $0.local[host] = data
        }
    }

    func update(_ data: Data, forHost host: String) throws {
        state.withLockUnchecked {
            $0.changes.append(.update)
            $0.local[host] = data
        }
    }

    func remove(forHost host: String) throws {
        state.withLockUnchecked {
            $0.changes.append(.remove)
            $0.local[host] = nil
        }
    }
}
