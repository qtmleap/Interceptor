//
//  Tuberose.swift
//  Interceptor
//
//  Created by devonly on 2025/08/18.
//  Copyright © 2025 QuantumLeap. All rights reserved.
//

import class Combine.AnyCancellable
import Mudmouth
import SwiftData
import SwiftUI
import UserNotifications

@MainActor
public final class Tuberose: ObservableObject {
    /// Hosts whose captured records can produce an access token.
    static let tokenHosts: [String] = [
        "api.lp1.av5ja.srv.nintendo.net",
        "app.splatoon2.nintendo.net",
        "app.smashbros.nintendo.net",
    ]

    private static let deletionDatesKey = "TokenDeletionDates"

    @AppStorage var activateOnForeground: Bool

    /// Saved hosts to use at the next VPN connection.
    let store: SSLProxyingListStore

    var options: [ProxyOption] {
        store.options
    }

    /// アクセストークン一覧
    @Published
    private(set) var tokens: [AccessToken] = []

    let mudmouth: Mudmouth
    private let storage: any TokenStorage
    private let consentStore: UserDefaults
    private var wasConsentGranted: Bool
    private var consentObservation: AnyCancellable?

    var isConnected: Bool {
        mudmouth.isConnected
    }

    private var isConsentGranted: Bool {
        CaptureAuthorization.isGranted(in: consentStore)
    }

    /// Tests should inject every dependency; the defaults are the production stores.
    init(
        store: SSLProxyingListStore? = nil,
        storage: any TokenStorage = KeychainTokenStorage(service: Bundle.main.bundleIdentifier!),
        consentStore: UserDefaults = CaptureAuthorization.defaults,
        preferences: UserDefaults = .standard,
        mudmouth: Mudmouth? = nil,
        observeLifecycle: Bool = true,
    ) {
        _activateOnForeground = AppStorage(wrappedValue: false, "ACTIVATE_ON_FOREGROUND", store: preferences)
        self.store = store ?? SSLProxyingListStore()
        self.storage = storage
        self.consentStore = consentStore
        self.mudmouth = mudmouth ?? .default
        wasConsentGranted = CaptureAuthorization.isGranted(in: consentStore)
        // Neither read the Keychain nor migrate synced tokens before the user agrees.
        if wasConsentGranted {
            loadStoredTokens()
        }
        guard observeLifecycle else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(didBecomeActiveNotification), name: UIApplication.didBecomeActiveNotification, object: nil)
        // Consent is granted by the consent screen, which writes the shared defaults directly.
        consentObservation = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.consentMayHaveChanged() }
    }

    func startVPNTunnel() async throws {
        try requireConsent()
        guard store.loadError == nil else { throw CaptureHostList.HostError.unavailable }
        // Validate before Mudmouth generates the certificate.
        let targets = try CaptureHostList.enabledTargets(in: options)
        try await mudmouth.startVPNTunnel(options: targets)
    }

    func stopVPNTunnel() {
        mudmouth.stopVPNTunnel()
    }

    func withdrawCaptureConsent() {
        CaptureAuthorization.revoke(in: consentStore)
        wasConsentGranted = false
        activateOnForeground = false
        stopVPNTunnel()
        // The certificate server and the tunnel watch the shared consent and close themselves.
        tokens = []
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    /// Refreshes tokens after a capture notification is tapped.
    func setToken(recordID rawID: String?) throws {
        try requireConsent()
        guard let rawID,
              let recordID = UUID(uuidString: rawID) else { return }
        var descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.id == recordID })
        descriptor.fetchLimit = 1
        guard try ModelContainer.default.mainContext.fetch(descriptor).first != nil else { return }
        // A delayed notification must not overwrite a newer token with an older record.
        try refreshTokensFromRecords()
    }

    func refreshTokensFromRecords(in context: ModelContext? = nil) throws {
        let context = context ?? ModelContainer.default.mainContext
        try requireConsent()
        for host in Self.tokenHosts {
            guard let token = try latestToken(forHost: host, in: context),
                  (try? storage.token(forHost: host)) != token else { continue }
            try storage.setToken(token, forHost: host)
        }
        loadStoredTokens()
    }

    private func latestToken(forHost host: String, in context: ModelContext) throws -> AccessToken? {
        let deletedAt = deletionDates[host] ?? .distantPast
        let recent = #Predicate<Record> { $0.request.host == host && $0.capturedAt > deletedAt }
        if let token = try firstToken(matching: recent, in: context) { return token }
        // Every request to a host is recorded, so newer API calls can push the token response out of the window.
        // The defaults are used because the user may have removed or renamed the host since the capture.
        let tokenPaths = SSLProxyingListStore.defaultOptions.first { $0.host == host }?.paths.map(\.path) ?? []
        for path in tokenPaths where path != "/" {
            let tokenPath = #Predicate<Record> {
                $0.request.host == host && $0.capturedAt > deletedAt && $0.path.starts(with: path)
            }
            if let token = try firstToken(matching: tokenPath, in: context) { return token }
        }
        return nil
    }

    private func firstToken(matching predicate: Predicate<Record>, in context: ModelContext) throws -> AccessToken? {
        var descriptor = FetchDescriptor<Record>(predicate: predicate, sortBy: [SortDescriptor(\Record.capturedAt, order: .reverse)])
        descriptor.fetchLimit = 50
        // Bad or unrelated responses are ignored; they must not erase saved tokens.
        return try context.fetch(descriptor).lazy.compactMap { try? Self.token(from: $0) }.first
    }

    static func token(from record: Record) throws -> AccessToken? {
        let host = record.request.host
        let headers = record.request.headers.values
        let cookies = record.request.cookies.values
        let gtokenHeader = headers.first { $0.key.caseInsensitiveCompare("X-GameWebToken") == .orderedSame }?.value
        switch host {
            case "app.smashbros.nintendo.net":
                guard let token = cookies.first(where: { $0.key == "super_smash_session" })?.value,
                      let gtoken = gtokenHeader else { return nil }
                return try AccessToken(contentId: .SMSP, host: host, gtoken: gtoken, accessToken: token, capturedAt: record.capturedAt)
            case "app.splatoon2.nintendo.net":
                guard let token = cookies.first(where: { $0.key == "iksm_session" })?.value,
                      let gtoken = gtokenHeader else { return nil }
                return try AccessToken(contentId: .SP2, host: host, gtoken: gtoken, accessToken: token, capturedAt: record.capturedAt)
            case "api.lp1.av5ja.srv.nintendo.net":
                guard let data = record.response.body,
                      let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let token = body["bulletToken"] as? String,
                      let gtoken = cookies.first(where: { $0.key == "_gtoken" })?.value else { return nil }
                return try AccessToken(contentId: .SP3, host: host, gtoken: gtoken, accessToken: token, capturedAt: record.capturedAt)
            default:
                return nil
        }
    }

    private func requireConsent() throws {
        guard isConsentGranted else { throw CaptureAuthorization.Failure.consentRequired }
    }

    private func loadStoredTokens() {
        // Capture configuration edits must not hide tokens that were already saved.
        let loaded = SSLProxyingListStore.defaultOptions.map(\.host).compactMap(storedToken)
        if loaded != tokens { tokens = loaded }
    }

    private func storedToken(forHost host: String) -> AccessToken? {
        do {
            if let local = try storage.token(forHost: host) { return local }
        } catch {
            // An unreadable item is not a missing one; do not replace it with older synced data.
            return nil
        }
        // A token deleted here must not come back from iCloud.
        guard deletionDates[host] == nil,
              let legacy = try? storage.legacyToken(forHost: host) else { return nil }
        // Copy previously synced data without deleting the cloud/other-device copy.
        try? storage.setToken(legacy, forHost: host)
        return legacy
    }

    private func consentMayHaveChanged() {
        let isGranted = isConsentGranted
        guard isGranted != wasConsentGranted else { return }
        wasConsentGranted = isGranted
        guard isGranted else {
            tokens = []
            return
        }
        loadStoredTokens()
        try? refreshTokensFromRecords()
    }

    @objc
    private func didBecomeActiveNotification() {
        guard isConsentGranted else { return }
        // Capture remains useful when notification permission is denied or no notification is tapped.
        try? refreshTokensFromRecords()
        if activateOnForeground {
            Task(priority: .background, operation: {
                try? await startVPNTunnel()
            })
        }
    }
}

/// Deletion never requires consent: a user who has withdrawn must still be able to erase their data.
extension Tuberose {
    /// When each host's token was deleted. Older records and synced copies must not restore it.
    private var deletionDates: [String: Date] {
        consentStore.dictionary(forKey: Self.deletionDatesKey) as? [String: Date] ?? [:]
    }

    /// Deletes this device's token for one host. Copies already in iCloud Keychain are kept but ignored.
    func deleteToken(forHost host: String) throws {
        try storage.deleteToken(forHost: host)
        consentStore.set(deletionDates.merging([host: .now]) { $1 }, forKey: Self.deletionDatesKey)
        tokens.removeAll { $0.host == host }
    }

    /// Attempts every host before reporting the first failure.
    func clearAllStoredTokens() throws {
        var firstError: (any Error)?
        // Hosts the user removed from the list may still have a token, so include the defaults.
        var seen = Set<String>()
        let hosts = (SSLProxyingListStore.defaultOptions + options).map(\.host).filter { seen.insert($0).inserted }
        for host in hosts {
            do { try deleteToken(forHost: host) } catch { firstError = firstError ?? error }
        }
        if let firstError { throw firstError }
    }

    /// Deletes the capture history and all stored tokens.
    func clearAllCapturedData(in context: ModelContext? = nil) throws {
        try clearAllHistory(in: context)
        try clearAllStoredTokens()
    }

    /// Deletes the capture history only; stored tokens are kept. Nothing is removed if any part fails.
    func clearAllHistory(in context: ModelContext? = nil) throws {
        let context = context ?? ModelContainer.default.mainContext
        do {
            // Delete the leaves explicitly too: they hold the secrets and may have lost their parent.
            try Self.deleteAll(RecordGroup.self, in: context)
            try Self.deleteAll(Record.self, in: context)
            try Self.deleteAll(HTTP.Request.self, in: context)
            try Self.deleteAll(HTTP.Response.self, in: context)
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    private static func deleteAll<Model: PersistentModel>(_: Model.Type, in context: ModelContext) throws {
        for model in try context.fetch(FetchDescriptor<Model>()) {
            context.delete(model)
        }
    }
}

public extension Tuberose {
    static let `default`: Tuberose = .init()
}

extension [String: String] {
    var host: String? {
        value(forKey: "Host")
    }

    var cookies: [String: String]? {
        guard let value: String = first(where: { $0.key.lowercased() == "cookie" })?.value as? String
        else {
            return nil
        }
        return value.split(separator: ";").reduce(into: [String: String]()) { result, component in
            let parts = component.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            if parts.count == 2, !parts[0].isEmpty {
                result[parts[0]] = parts[1]
            }
        }
    }

    func value(forKey key: String) -> String? {
        first(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame })?.value
    }
}

extension [String: Any] {
    func value(forKey key: String) -> Any? {
        first(where: { $0.key == key })?.value
    }
}

extension [HTTP.Parameter] {
    var host: String? {
        value(forKey: "Host")
    }

    func value(forKey key: String) -> String? {
        first(where: { $0.key == key })?.value
    }
}

extension [AnyHashable: Any] {
    func data(forKey key: String) -> Data? {
        guard let value = (self[key] as? String).map(\.base64DecodedString),
              let data: Data = value?.data(using: .utf8)
        else {
            return nil
        }
        return data
    }
}
