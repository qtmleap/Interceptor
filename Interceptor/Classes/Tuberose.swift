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
import SwiftyLogger
import UserNotifications

@MainActor
public final class Tuberose: ObservableObject {
    /// Hosts whose captured records can produce an access token.
    nonisolated static let tokenHosts: [String] = [
        "api.lp1.av5ja.srv.nintendo.net",
        "app.splatoon2.nintendo.net",
        "app.smashbros.nintendo.net",
    ]

    /// Takes the history, the dates each host was examined up to and the token paths.
    typealias TokenScan = @Sendable (ModelContainer, [String: Date], [String: [String]], _ lockURL: URL?) async throws
        -> [TokenRecordScanner.Result]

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

    /// Why `tokens` may be behind what was captured; shown with a retry until a refresh succeeds.
    @Published
    var tokenRefreshError: String?

    /// Numbers the refreshes, so that one overtaken by a later one does not report how it went.
    private var latestTokenRefresh = 0

    /// The refresh started by the app or a screen, kept so that leaving the foreground ends it.
    var tokenRefreshTask: Task<Void, Never>?

    /// Why capture last failed to start or stop; shown to the user until dismissed.
    @Published
    var lastConnectionError: String? {
        didSet { connectionErrorKind = .start }
    }

    /// What `lastConnectionError` is about.
    var connectionErrorKind = ConnectionErrorKind.start

    /// Set only by the capture controls.
    @Published
    var isUpdatingConnection = false

    /// Why the tunnel went down without being asked to; shown until dismissed.
    @Published
    var lastDisconnectError: String?

    /// Changes whenever the history was written or deleted, so open lists reload their copies.
    @Published
    private(set) var historyRevision = 0

    /// Why the tunnel could not record the last exchange, as a fixed category.
    @Published
    private(set) var recordingError: String?

    /// Deletion and withdrawal outlive the screens that start them, so their progress and failures are kept here.
    @Published
    var isDeletingSavedData = false

    /// Why saved data could not be deleted; shown until acknowledged.
    @Published
    var pendingDataErasure: PendingError?

    /// Deleting the plugin diagnostics alone, which storage recovery offers and may be replaced during.
    @Published
    var isDeletingPluginDiagnostics = false

    /// Why they could not be deleted; kept apart, so that it never takes the place of another failure.
    @Published
    var pendingDiagnosticsErasure: PendingError?

    @Published
    var isWithdrawingConsent = false

    /// What the last withdrawal could not finish; shown until acknowledged.
    @Published
    var pendingWithdrawal: PendingError?

    /// The screens on display that can show those failures.
    @Published
    var errorSurfaces: [PendingErrorSurface] = []

    var withdrawal: Task<ConsentWithdrawalResult, Never>?

    /// Newest capture already examined per token host, so it is not parsed again.
    private(set) var lastProcessedRecordDate: [String: Date] = [:]

    let mudmouth: Mudmouth
    /// Resolved on use, so that neither shared instance builds the other while being built.
    private let historyProvider: @MainActor () -> HistoryStorage
    /// Reads the records for tokens off the main actor; tests delay it.
    var scanTokens: TokenScan = { container, since, paths, lockURL in
        try await detachedCancellable {
            try TokenRecordScanner.scan(Tuberose.tokenHosts, in: container, after: since, paths: paths, lockURL: lockURL)
        }
    }

    /// Tests replace the lock shared with the tunnel; `nil` is the shared one.
    var historyLockURL: URL?
    /// Tests replace the file that tells the tunnel of an erasure; `nil` is the shared one.
    var historyEpochURL: URL?
    /// Tests shorten how long a deletion of the history waits for that lock.
    var historyLockTimeout = HistoryEraser.lockTimeout
    /// Tests expire the background time of a deletion.
    var backgroundTasks = BackgroundTaskSource.live
    var historyObservation: AnyCancellable?
    let pendingRevocations: PendingRevocationStore
    private let storage: any TokenStorage
    private let consentStore: UserDefaults
    private var wasConsentGranted: Bool
    /// Advanced by every withdrawal, so that a start waiting across one does not go on.
    private(set) var consentGeneration = 0
    private var consentObservation: AnyCancellable?
    let diagnostics: PluginExecutionDiagnosticsStore
    let vpn: VPNStatusSource
    let stopWaiter: VPNStopWaiter
    let connect: VPNStart?
    let disconnect: (@MainActor () -> Void)?
    /// Tests replace the stop that can fail; `nil` falls back to `disconnect`, then to Mudmouth.
    let requestStop: (@MainActor () async throws -> Void)?
    /// Whether the history store is closed for recovery.
    let isStorageRecoveryActive: @MainActor () -> Bool
    let captureFailures: CaptureFailureSource
    /// The tunnel was up or starting, and nothing here has asked it to stop since.
    var isExpectingCapture = false
    /// The stop of the tunnel being requested. Every stop joins it, and every start waits it out.
    var activeStop: Task<Void, any Error>?
    /// The user stopped capture, so Auto Connect leaves it off until a start or a trip to the background.
    private(set) var isAutoConnectSuppressedByManualStop = false

    var enabledCaptureHosts: [String] {
        store.loadError == nil ? options.filter(\.capture).map(\.host) : []
    }

    var isConsentGranted: Bool {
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
        connect: VPNStart? = nil,
        disconnect: (@MainActor () -> Void)? = nil,
        requestStop: (@MainActor () async throws -> Void)? = nil,
        isStorageRecoveryActive: @escaping @MainActor () -> Bool = { false },
        historyStorage: @escaping @MainActor () -> HistoryStorage = { .shared },
        captureFailures: CaptureFailureSource = .live,
        observeLifecycle: Bool = true,
        notifications: NotificationCenter = .default,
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
        self.requestStop = requestStop
        self.isStorageRecoveryActive = isStorageRecoveryActive
        historyProvider = historyStorage
        self.captureFailures = captureFailures
        wasConsentGranted = CaptureAuthorization.isGranted(in: consentStore)
        // Neither read the Keychain nor migrate synced tokens before the user agrees.
        if wasConsentGranted {
            loadStoredTokensReportingFailure()
        }
        guard observeLifecycle else { return }
        reloadRecordingError()
        observeHistoryChanges()
        isExpectingCapture = vpnStatus.isCaptureRunning
        observeVPNStatus()
        notifications.addObserver(self, selector: #selector(didBecomeActiveNotification), name: UIApplication.didBecomeActiveNotification, object: nil)
        for name in [UIApplication.willResignActiveNotification, UIApplication.didEnterBackgroundNotification] {
            notifications.addObserver(self, selector: #selector(cancelTokenRefresh), name: name, object: nil)
        }
        let background = UIApplication.didEnterBackgroundNotification
        notifications.addObserver(self, selector: #selector(didEnterBackgroundNotification), name: background, object: nil)
        // Consent is granted by the consent screen, which writes the shared defaults directly.
        consentObservation = NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.consentMayHaveChanged() }
    }

    /// The only way to the history. No container is kept here, so none survives a reset.
    var historyStorage: HistoryStorage {
        historyProvider()
    }

    /// The part of a withdrawal that cannot fail. The stop of the tunnel is only requested;
    /// `withdrawCaptureConsentAndWait` also confirms it.
    func revokeCaptureConsent() {
        CaptureAuthorization.revoke(in: consentStore)
        wasConsentGranted = false
        consentGeneration += 1
        cancelTokenRefresh()
        activateOnForeground = false
        setAutoConnectSuppressed(false)
        lastConnectionError = nil
        lastProcessedRecordDate = [:]
        stopVPNTunnel()
        lastDisconnectError = nil
        // The certificate server and the tunnel watch the shared consent and close themselves.
        tokens = []
        tokenRefreshError = nil
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        UNUserNotificationCenter.current().removeAllDeliveredNotifications()
    }

    func setAutoConnectSuppressed(_ isSuppressed: Bool) {
        isAutoConnectSuppressedByManualStop = isSuppressed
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

    /// Reads and parses records off the main actor, then stores what changed. A failure is also kept in
    /// `tokenRefreshError`, and `tokens` stay as they were last loaded.
    func refreshTokensFromRecords(in context: ModelContext? = nil) async throws {
        try requireConsent()
        let since = lastProcessedRecordDate.merging(deletionDates) { max($0, $1) }
        // The defaults are used because the user may have removed or renamed a host since the capture.
        let paths = Dictionary(uniqueKeysWithValues: SSLProxyingListStore.defaultOptions.map { ($0.host, $0.paths.map(\.path)) })
        latestTokenRefresh += 1
        let refresh = latestTokenRefresh
        do {
            let (results, generation) = try await historyStorage.withHistoryContainer { [scanTokens, historyLockURL] container, generation in
                try await (scanTokens(context?.container ?? container, since, paths, historyLockURL), generation)
            }
            // Nothing is stored for a refresh that was given up on while it read.
            try Task.checkCancellation()
            try applyScanResults(results, from: generation)
            // What was read from a history that is gone by now says nothing about the current one.
            if refresh == latestTokenRefresh, historyStorage.isCurrent(generation) { tokenRefreshError = nil }
        } catch {
            if refresh == latestTokenRefresh { noteTokenRefreshFailure(error) }
            throw error
        }
    }

    /// Stores what a scan found, unless the history it read has been reset or closed for recovery meanwhile.
    func applyScanResults(_ results: [TokenRecordScanner.Result], from generation: Int) throws {
        // Consent and deletions may have changed while parsing.
        try requireConsent()
        guard historyStorage.isCurrent(generation) else { return }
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
        try loadStoredTokens()
    }

    private func consentMayHaveChanged() {
        let isGranted = isConsentGranted
        guard isGranted != wasConsentGranted else { return }
        wasConsentGranted = isGranted
        guard isGranted else {
            consentGeneration += 1
            setAutoConnectSuppressed(false)
            cancelTokenRefresh()
            tokens = []
            tokenRefreshError = nil
            return
        }
        loadStoredTokensReportingFailure()
        scheduleTokenRefresh()
    }

    @objc
    private func didBecomeActiveNotification() {
        guard isConsentGranted else { return }
        // Capture remains useful when notification permission is denied or no notification is tapped.
        scheduleTokenRefresh()
        Task { await autoConnect() }
    }

    /// Unlike Control Center or an alert, this is leaving the app, so the next return may connect again.
    @objc
    private func didEnterBackgroundNotification() {
        setAutoConnectSuppressed(false)
    }
}

private extension Tuberose {
    /// A host that cannot be read keeps the token it showed, and the others are loaded before this throws.
    func loadStoredTokens() throws {
        var isUnreadable = false
        // Capture configuration edits must not hide tokens that were already saved.
        let loaded = SSLProxyingListStore.defaultOptions.map(\.host).compactMap { host in
            do {
                return try storedToken(forHost: host)
            } catch {
                SwiftyLogger.error("Failed to read the token of \(host): \(error)")
                isUnreadable = true
                return tokens.first { $0.host == host }
            }
        }
        if loaded != tokens { tokens = loaded }
        if isUnreadable { throw TokenStorageUnreadable() }
    }

    /// `loadStoredTokens` outside a refresh, which would otherwise report the failure.
    func loadStoredTokensReportingFailure() {
        do { try loadStoredTokens() } catch { noteTokenRefreshFailure(error) }
    }

    /// `nil` only when no token is stored. An unreadable item is not a missing one, and throws rather than be replaced with
    /// older synced data.
    func storedToken(forHost host: String) throws -> AccessToken? {
        if let local = try storage.token(forHost: host) { return local }
        // A token deleted here must not come back from iCloud.
        guard deletionDates[host] == nil,
              let legacy = try? storage.legacyToken(forHost: host) else { return nil }
        // Copy previously synced data without deleting the cloud/other-device copy.
        try? storage.setToken(legacy, forHost: host)
        return legacy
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
    static let `default`: Tuberose = .init(isStorageRecoveryActive: { HistoryStorage.shared.state != .ready })
}
