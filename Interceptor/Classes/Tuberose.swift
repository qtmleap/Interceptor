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

    /// Takes the history, the dates each host was examined up to, the token paths and what to leave out.
    typealias TokenScan = @Sendable (
        ModelContainer, [String: Date], [String: [String]], _ excluded: TokenRecordScanner.Exclusions, _ lockURL: URL?,
    ) async throws -> [TokenRecordScanner.Result]

    @AppStorage var activateOnForeground: Bool

    /// Saved hosts to use at the next VPN connection.
    let store: SSLProxyingListStore

    var options: [ProxyOption] {
        store.options
    }

    /// アクセストークン一覧
    @Published
    var tokens: [AccessToken] = []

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
    var lastProcessedRecordDate: [String: Date] = [:]
    /// Advanced by every token deletion, so that a scan under way across one is not applied.
    var tokenDeletionGeneration = 0
    /// Advanced before the main actor reads or writes the stored tokens, so that an earlier read is not shown over that.
    var tokenLoadGeneration = 0
    /// The read of the stored tokens at launch; tests wait for it.
    private(set) var initialTokenLoad: Task<Void, Never>?

    /// Advanced by every return to the app and every trip to the background; an automatic start belongs to one.
    var foregroundSession: UInt64 = 0
    var isForegroundActive = true
    var autoConnectTask: Task<Void, Never>?

    let mudmouth: Mudmouth
    /// Resolved on use, so that neither shared instance builds the other while being built.
    private let historyProvider: @MainActor () -> HistoryStorage
    /// Reads the records for tokens off the main actor; tests delay it.
    var scanTokens: TokenScan = { container, since, paths, excluded, lockURL in
        try await detachedCancellable {
            try TokenRecordScanner.scan(
                Tuberose.tokenHosts, in: container, after: since, paths: paths, excluding: excluded, lockURL: lockURL,
            )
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
    let storage: any TokenStorage
    let consentStore: UserDefaults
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
        // Neither read the Keychain nor migrate synced tokens before the user agrees. The launch does not wait for it.
        if wasConsentGranted {
            initialTokenLoad = Task { [weak self] in await self?.loadStoredTokensOffMain() }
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
        let since = lastProcessedRecordDate
        // Taken before the reads, so that a deletion made during them discards what they find.
        let deletions = tokenDeletionGeneration
        // The defaults are used because the user may have removed or renamed a host since the capture.
        let paths = Dictionary(uniqueKeysWithValues: SSLProxyingListStore.defaultOptions.map { ($0.host, $0.paths.map(\.path)) })
        latestTokenRefresh += 1
        let refresh = latestTokenRefresh
        do {
            let (results, generation) = try await historyStorage.withHistoryContainer { [scanTokens, historyLockURL] container, generation in
                let container = context?.container ?? container
                let excluded = try await updateTokenDeletionBoundaries(in: container)
                return try await (scanTokens(container, since, paths, excluded, historyLockURL), generation)
            }
            // Nothing is stored for a refresh that was given up on while it read.
            try Task.checkCancellation()
            try applyScanResults(results, from: generation, deletions: deletions)
            // What was read from a history that is gone by now says nothing about the current one.
            if refresh == latestTokenRefresh, historyStorage.isCurrent(generation) { tokenRefreshError = nil }
        } catch {
            if refresh == latestTokenRefresh { noteTokenRefreshFailure(error) }
            throw error
        }
    }

    /// Stores what a scan found, unless the history it read has been reset or closed for recovery meanwhile, or a token
    /// was deleted since `deletions`, the `tokenDeletionGeneration` of when it started.
    func applyScanResults(_ results: [TokenRecordScanner.Result], from generation: Int, deletions: Int? = nil) throws {
        // Consent and deletions may have changed while parsing.
        try requireConsent()
        guard historyStorage.isCurrent(generation), deletions == nil || deletions == tokenDeletionGeneration else { return }
        // Also when a later write fails, so that the launch's read does not overwrite what this one stored.
        tokenLoadGeneration += 1
        for result in results {
            // An overlapping refresh already handled something at least as new.
            guard result.newest > (lastProcessedRecordDate[result.host] ?? .distantPast) else { continue }
            // The scan left out what was deleted, whenever the clock says it was captured. Asked again before storing.
            if let match = result.match, !isDeletedToken(match.token, forHost: result.host),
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
}

public extension Tuberose {
    static let `default`: Tuberose = .init(isStorageRecoveryActive: { HistoryStorage.shared.state != .ready })
}
