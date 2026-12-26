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
    func setToken(_ token: AccessToken, forHost host: String) throws
    /// Removes the token from this device only.
    func deleteToken(forHost host: String) throws
    /// Reads a token that an old version synced through iCloud Keychain.
    func legacyToken(forHost host: String) throws -> AccessToken?
}

/// Stores tokens on this device only.
/// NOTE: KeychainAccess also matches synced items by default, so every call opts out explicitly.
struct KeychainTokenStorage: TokenStorage {
    let service: String

    private var localKeychain: Keychain {
        Keychain(service: service).synchronizable(false).accessibility(.afterFirstUnlockThisDeviceOnly)
    }

    private var legacyKeychain: Keychain {
        Keychain(service: service).synchronizable(true)
    }

    func token(forHost host: String) throws -> AccessToken? {
        try Self.decode(localKeychain.getData(host, ignoringAttributeSynchronizable: false))
    }

    func legacyToken(forHost host: String) throws -> AccessToken? {
        try Self.decode(legacyKeychain.getData(host, ignoringAttributeSynchronizable: false))
    }

    func setToken(_ token: AccessToken, forHost host: String) throws {
        let data = try JSONEncoder().encode(token)
        guard try localKeychain.getData(host, ignoringAttributeSynchronizable: false) != nil else {
            try localKeychain.set(data, key: host, ignoringAttributeSynchronizable: false)
            return
        }
        // KeychainAccess always includes synced items when updating, which would rewrite the iCloud copy.
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrAccount: host,
            kSecAttrSynchronizable: false,
        ]
        let attributes: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        guard status == errSecSuccess else { throw Status(status: status) }
    }

    func deleteToken(forHost host: String) throws {
        try localKeychain.remove(host, ignoringAttributeSynchronizable: false)
    }

    private static func decode(_ data: Data?) throws -> AccessToken? {
        try data.map { try JSONDecoder().decode(AccessToken.self, from: $0) }
    }
}
