//
//  Tuberose.swift
//  Interceptor
//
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
    nonisolated static let tokenHosts: [String] = [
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

    /// Why capture last failed to start; shown to the user until dismissed.
    @Published
    var lastConnectionError: String?

    @Published
    private(set) var isUpdatingConnection = false

    /// Why the tunnel went down without being asked to; shown until dismissed.
    @Published
    var lastDisconnectError: String?

    /// Changes whenever the history was written or deleted, so open lists reload their copies.
    @Published
    private(set) var historyRevision = 0

    /// Why the tunnel could not record the last exchange, as a fixed category.
    @Published
    private(set) var recordingError: String?

    /// Why saved data could not be erased on withdrawal; shown until dismissed.
    @Published
    var dataErasureError: String?

    /// Newest capture already examined per token host, so it is not parsed again.
    private(set) var lastProcessedRecordDate: [String: Date] = [:]

    let mudmouth: Mudmouth
    private var containerOverride: ModelContainer?
    /// Tests replace the lock shared with the tunnel; `nil` is the shared one.
    var historyLockURL: URL?
    var historyObservation: AnyCancellable?
    private let pendingRevocations: PendingRevocationStore
    private let storage: any TokenStorage
    private let consentStore: UserDefaults
    private var wasConsentGranted: Bool
    private var consentObservation: AnyCancellable?
    let diagnostics: PluginExecutionDiagnosticsStore
    let vpn: VPNStatusSource
    private let stopWaiter: VPNStopWaiter
    private let connect: (@MainActor () async throws -> Void)?
    private let disconnect: (@MainActor () -> Void)?
    /// The tunnel was up or starting, and nothing here has asked it to stop since.
    var isExpectingCapture = false

    var enabledCaptureHosts: [String] {
        store.loadError == nil ? options.filter(\.capture).map(\.host) : []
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
        pendingRevocations: PendingRevocationStore = .shared,
        diagnostics: PluginExecutionDiagnosticsStore = .shared,
        vpn: VPNStatusSource? = nil,
        stopWaiter: VPNStopWaiter = VPNStopWaiter(),
        connect: (@MainActor () async throws -> Void)? = nil,
        disconnect: (@MainActor () -> Void)? = nil,
        observeLifecycle: Bool = true,
    ) {
        _activateOnForeground = AppStorage(wrappedValue: false, "ACTIVATE_ON_FOREGROUND", store: preferences)
        self.store = store ?? SSLProxyingListStore()
        self.storage = storage
        self.consentStore = consentStore
        self.pendingRevocations = pendingRevocations
        self.mudmouth = mudmouth ?? .default
        self.diagnostics = diagnostics
        self.vpn = vpn ?? .live(mudmouth ?? .default)
        self.stopWaiter = stopWaiter
        self.connect = connect
        self.disconnect = disconnect
        wasConsentGranted = CaptureAuthorization.isGranted(in: consentStore)
        // Neither read the Keychain nor migrate synced tokens before the user agrees.
        if wasConsentGranted {
            loadStoredTokens()
        }
        guard observeLifecycle else { return }
        reloadRecordingError()
        observeHistoryChanges()
        isExpectingCapture = vpnStatus.isCaptureRunning
        observeVPNStatus()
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
        lastDisconnectError = nil
        if let connect {
            try await connect()
        } else {
            try await mudmouth.startVPNTunnel(options: targets)
        }
        isExpectingCapture = true
        lastConnectionError = nil
    }

    func stopVPNTunnel() {
        isExpectingCapture = false
        if let disconnect {
            disconnect()
        } else {
            mudmouth.stopVPNTunnel()
        }
    }

    /// The one entry point of the start and stop controls, so they are all disabled while either is working.
    func updateCapture(enabled: Bool) async throws {
        guard !isCaptureControlDisabled else { return }
        isUpdatingConnection = true
        defer { isUpdatingConnection = false }
        guard enabled else { return stopVPNTunnel() }
        try await startVPNTunnel()
    }

    /// The start used by the setup flow: reports instead of silently doing nothing while the state is changing.
    func startCapture() async throws {
        if isConnected { return }
        guard !isCaptureControlDisabled else { throw CaptureControlError.stateChanging }
        try await updateCapture(enabled: true)
    }

    /// Stops the running tunnel and starts it again, so it reopens the shared store.
    func restartCapture() async {
        guard !isCaptureControlDisabled else { return }
        isUpdatingConnection = true
        defer { isUpdatingConnection = false }
        await reportingConnectionFailure {
            self.stopVPNTunnel()
            guard await self.stopWaiter.waitUntilStopped(self.vpn.current) else { throw CaptureControlError.stateChanging }
            try await self.startVPNTunnel()
        }
    }

    /// `updateCapture` with the failure published instead of thrown.
    func setCapture(enabled: Bool) async {
        await reportingConnectionFailure { try await self.updateCapture(enabled: enabled) }
    }

    /// Starts capture on foreground when the user asked for it. `connect` exists for tests.
    func autoConnect(connect override: (@MainActor () async throws -> Void)? = nil) async {
        guard activateOnForeground, isConsentGranted, !isUpdatingConnection else { return }
        // A plugin the user revoked may still hold its grant, so nothing reconnects on its own.
        guard !pendingRevocations.hasPending else {
            lastConnectionError = String(localized: "AUTO_CONNECT_REVOCATION_PENDING")
            return
        }
        isUpdatingConnection = true
        defer { isUpdatingConnection = false }
        // Read again: at launch the observed status may not be loaded yet.
        let status = await vpn.current()
        guard !status.isCaptureRunning, status != .disconnecting else { return }
        await reportingConnectionFailure {
            if let override {
                try await override()
            } else {
                try await self.startVPNTunnel()
            }
        }
    }

    private func reportingConnectionFailure(_ operation: () async throws -> Void) async {
        do {
            try await operation()
            lastConnectionError = nil
        } catch is CancellationError {
            // A newer request superseded this one.
        } catch {
            lastConnectionError = error.localizedDescription
        }
    }

    /// Tests replace the shared history with their own.
    func useHistoryContainer(_ container: ModelContainer) {
        containerOverride = container
    }

    /// Mudmouth keeps one shared container, so nothing is cached here across a history reset.
    func historyContainer() throws -> ModelContainer {
        try containerOverride ?? ModelContainer.openShared()
    }

    func withdrawCaptureConsent() {
        CaptureAuthorization.revoke(in: consentStore)
        wasConsentGranted = false
        activateOnForeground = false
        lastConnectionError = nil
        lastProcessedRecordDate = [:]
        stopVPNTunnel()
        lastDisconnectError = nil
        do {
            try diagnostics.clear()
        } catch {
            dataErasureError = error.localizedDescription
        }
        // The certificate server and the tunnel watch the shared consent and close themselves.
        tokens = []
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    func historyDidChange() {
        historyRevision += 1
        reloadRecordingError()
    }

    func reloadRecordingError() {
        let error = ProxyRecorder.lastRecordingError()
        if error != recordingError { recordingError = error }
    }

    /// After a deletion, so that what is captured from now on is examined again.
    func forgetProcessedRecords() {
        lastProcessedRecordDate = [:]
    }

    /// Refreshes tokens after a capture notification is tapped.
    func setToken(recordID rawID: String?) async throws {
        try requireConsent()
        guard let rawID,
              let recordID = UUID(uuidString: rawID) else { return }
        var descriptor = FetchDescriptor<Record>(predicate: #Predicate { $0.id == recordID })
        descriptor.fetchLimit = 1
        guard try historyContainer().mainContext.fetch(descriptor).first != nil else { return }
        // A delayed notification must not overwrite a newer token with an older record.
        try await refreshTokensFromRecords()
    }

    /// Reads and parses records off the main actor, then stores what changed.
    func refreshTokensFromRecords(in context: ModelContext? = nil) async throws {
        try requireConsent()
        let container = try context?.container ?? historyContainer()
        let since = lastProcessedRecordDate.merging(deletionDates) { max($0, $1) }
        // The defaults are used because the user may have removed or renamed a host since the capture.
        let paths = Dictionary(uniqueKeysWithValues: SSLProxyingListStore.defaultOptions.map { ($0.host, $0.paths.map(\.path)) })
        let results = try await Task.detached(priority: .userInitiated) {
            try TokenRecordScanner.scan(Self.tokenHosts, in: container, after: since, paths: paths)
        }.value
        // Consent and deletions may have changed while parsing.
        try requireConsent()
        for result in results {
            // An overlapping refresh already handled something at least as new.
            guard result.newest > (lastProcessedRecordDate[result.host] ?? .distantPast) else { continue }
            if let match = result.match, match.capturedAt > (deletionDates[result.host] ?? .distantPast),
               (try? storage.token(forHost: result.host)) != match.token
            {
                try storage.setToken(match.token, forHost: result.host)
            }
            lastProcessedRecordDate[result.host] = result.newest
        }
        loadStoredTokens()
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
        Task { try? await refreshTokensFromRecords() }
    }

    @objc
    private func didBecomeActiveNotification() {
        guard isConsentGranted else { return }
        // Capture remains useful when notification permission is denied or no notification is tapped.
        Task { try? await refreshTokensFromRecords() }
        Task { await autoConnect() }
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
}

public extension Tuberose {
    static let `default`: Tuberose = .init()
}
