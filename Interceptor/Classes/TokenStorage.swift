//
//  TokenStorage.swift
//  Interceptor
//
//  Copyright © 2026 QuantumLeap. All rights reserved.
//

import Foundation
import KeychainAccess

/// Persists extracted tokens. Production uses the Keychain; tests inject an in-memory store.
protocol TokenStorage: Sendable {
    /// Returns nil only when no token is stored.
    func token(forHost host: String) throws -> AccessToken?
    /// `shouldWrite` is asked after what has to be read ahead of the write, right before what is stored changes. Returns
    /// false, with nothing changed, when it answers no.
    func setToken(_ token: AccessToken, forHost host: String, shouldWrite: () -> Bool) throws -> Bool
    /// Removes the token from this device only.
    func deleteToken(forHost host: String) throws
    /// Reads a token that an old version synced through iCloud Keychain.
    func legacyToken(forHost host: String) throws -> AccessToken?
}

extension TokenStorage {
    /// Stores unconditionally.
    func setToken(_ token: AccessToken, forHost host: String) throws {
        _ = try setToken(token, forHost: host) { true }
    }
}

/// The Keychain calls of `KeychainTokenStorage`, which tests replace to hold a read and to count the changes.
protocol TokenKeychainItems: Sendable {
    /// `synchronized` picks the copy an old version synced through iCloud Keychain.
    func data(forHost host: String, synchronized: Bool) throws -> Data?
    /// Adds this device's item without reading first.
    func add(_ data: Data, forHost host: String) throws
    func update(_ data: Data, forHost host: String) throws
    /// Removes this device's item only.
    func remove(forHost host: String) throws
}

/// NOTE: KeychainAccess also matches synced items by default, so every call opts out explicitly.
struct SystemTokenKeychainItems: TokenKeychainItems {
    let service: String

    private var localKeychain: Keychain {
        Keychain(service: service).synchronizable(false).accessibility(.afterFirstUnlockThisDeviceOnly)
    }

    private var legacyKeychain: Keychain {
        Keychain(service: service).synchronizable(true)
    }

    func data(forHost host: String, synchronized: Bool) throws -> Data? {
        try (synchronized ? legacyKeychain : localKeychain).getData(host, ignoringAttributeSynchronizable: false)
    }

    /// Not `Keychain.set`, which reads before it writes and so could block between the caller's check and the change.
    func add(_ data: Data, forHost host: String) throws {
        let item = query(forHost: host).merging(attributes(data)) { $1 }
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Status(status: status) }
    }

    /// KeychainAccess always includes synced items when updating, which would rewrite the iCloud copy.
    func update(_ data: Data, forHost host: String) throws {
        let status = SecItemUpdate(query(forHost: host) as CFDictionary, attributes(data) as CFDictionary)
        guard status == errSecSuccess else { throw Status(status: status) }
    }

    func remove(forHost host: String) throws {
        try localKeychain.remove(host, ignoringAttributeSynchronizable: false)
    }

    private func query(forHost host: String) -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: host,
            kSecAttrSynchronizable: false,
        ]
    }

    private func attributes(_ data: Data) -> [CFString: Any] {
        [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
    }
}

/// Stores tokens on this device only.
struct KeychainTokenStorage: TokenStorage {
    private let items: any TokenKeychainItems

    init(service: String) {
        items = SystemTokenKeychainItems(service: service)
    }

    init(items: any TokenKeychainItems) {
        self.items = items
    }

    func token(forHost host: String) throws -> AccessToken? {
        try Self.decode(items.data(forHost: host, synchronized: false))
    }

    func legacyToken(forHost host: String) throws -> AccessToken? {
        try Self.decode(items.data(forHost: host, synchronized: true))
    }

    func setToken(_ token: AccessToken, forHost host: String, shouldWrite: () -> Bool) throws -> Bool {
        let data = try JSONEncoder().encode(token)
        let isStored = try items.data(forHost: host, synchronized: false) != nil
        // Asked only now, as the read may have blocked for long.
        guard shouldWrite() else { return false }
        if isStored {
            try items.update(data, forHost: host)
        } else {
            try items.add(data, forHost: host)
        }
        return true
    }

    func deleteToken(forHost host: String) throws {
        try items.remove(forHost: host)
    }

    private static func decode(_ data: Data?) throws -> AccessToken? {
        try data.map { try JSONDecoder().decode(AccessToken.self, from: $0) }
    }
}
