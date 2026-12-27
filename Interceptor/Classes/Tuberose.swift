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

    /// Deleting the saved tokens alone, which storage recovery offers and may be replaced during.
    @Published
    var isDeletingStoredTokens = false

    /// Why tokens could not be deleted, oldest first. Several hosts may fail before the first is acknowledged.
    @Published
    var pendingTokenErasures: [PendingError] = []

    var pendingTokenErasure: PendingError? {
        pendingTokenErasures.first
    }

    /// The hosts whose token alone is being deleted.
    var deletingTokenHosts: Set<String> = []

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
    /// Advanced by every load of the stored tokens, so that an earlier one is not shown over a later one.
    var tokenLoadGeneration = 0
    /// Ends when the latest scan is stored, which the next one waits for.
    var tokenApplication: Task<Void, Never>?
    /// The load of the stored tokens at launch or on consent; tests wait for it.
    private(set) var storedTokenLoad: Task<Void, Never>?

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
    /// Tests hold a batch of a deletion while it has the lock.
    var historySave: @Sendable (ModelContext) throws -> Void = { try $0.save() }
    /// The token deletions that outlive the process; tests fail its writes.
    var tokenDeletionJournal: TokenDeletionJournal
    let erasureLedger: HistoryErasureLedger
    var hasReportedIncompleteErasure = false
    var historyObservation: AnyCancellable?
    let pendingRevocations: PendingRevocationStore
    let tokenKeychain: TokenKeychainWorker
    let consentStore: UserDefaults
    private var wasConsentGranted: Bool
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

    /// Advanced by every withdrawal, so that a start or a write waiting across one does not go on.
    var consentGeneration: Int {
        tokenKeychain.consentGeneration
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
        erasureLedger: HistoryErasureLedger? = nil,
        tokenDeletionJournal: TokenDeletionJournal = .shared,
        observeLifecycle: Bool = true,
        notifications: NotificationCenter = .default,
    ) {
        _activateOnForeground = AppStorage(wrappedValue: false, "ACTIVATE_ON_FOREGROUND", store: preferences)
        self.store = store ?? SSLProxyingListStore()
        tokenKeychain = TokenKeychainWorker(storage: storage)
        self.tokenDeletionJournal = tokenDeletionJournal
        self.consentStore = consentStore
        self.erasureLedger = erasureLedger ?? HistoryErasureLedger(marker: HistoryErasureMarker(defaults: preferences))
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
            loadStoredTokensSoon()
        }
        guard observeLifecycle else { return }
        reportIncompleteErasure()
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
        tokenKeychain.invalidateConsent()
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
        // Settled ahead, so that what this refresh settles does not make its own scan stale.
        // A journal that cannot be read now is reported by the refresh below.
        if let pending = try? tokenLedger.snapshot().pendingDeletions, !pending.isEmpty {
            await tokenKeychain.settleDeletions(ledger: tokenLedger)
        }
        // Withdrawn meanwhile.
        try requireConsent()
        let since = lastProcessedRecordDate
        // Taken before the reads, so that a deletion made during them discards what they find.
        let deletions = tokenDeletionGeneration
        // Likewise for a withdrawal, also one followed by a new consent.
        let consent = consentGeneration
        // The defaults are used because the user may have removed or renamed a host since the capture.
        let paths = Dictionary(uniqueKeysWithValues: SSLProxyingListStore.defaultOptions.map { ($0.host, $0.paths.map(\.path)) })
        latestTokenRefresh += 1
        let refresh = latestTokenRefresh
        do {
            let (results, generation) = try await historyStorage.withHistoryContainer { [scanTokens, historyLockURL] container, generation in
                let container = context?.container ?? container
                let excluded = try await updateTokenDeletionBoundaries(in: container)
                let found = try await scanTokens(container, since, paths, excluded, historyLockURL)
                return (found.filter { !excluded.hosts.contains($0.host) }, generation)
            }
            // Nothing is stored for a refresh that was given up on while it read.
            try Task.checkCancellation()
            try await applyScanResults(results, from: generation, deletions: deletions, consent: consent)
            // What was read from a history that is gone by now says nothing about the current one.
            if refresh == latestTokenRefresh, historyStorage.isCurrent(generation) { tokenRefreshError = nil }
        } catch {
            if refresh == latestTokenRefresh { noteTokenRefreshFailure(error) }
            throw error
        }
    }

    private func consentMayHaveChanged() {
        let isGranted = isConsentGranted
        guard isGranted != wasConsentGranted else { return }
        wasConsentGranted = isGranted
        guard isGranted else {
            tokenKeychain.invalidateConsent()
            setAutoConnectSuppressed(false)
            cancelTokenRefresh()
            tokens = []
            tokenRefreshError = nil
            return
        }
        loadStoredTokensSoon()
        scheduleTokenRefresh()
    }

    private func loadStoredTokensSoon() {
        storedTokenLoad = Task { [weak self] in await self?.loadStoredTokensReportingFailure() }
    }
}

public extension Tuberose {
    static let `default`: Tuberose = .init(
        isStorageRecoveryActive: { HistoryStorage.shared.state != .ready }, erasureLedger: .shared,
    )
}
