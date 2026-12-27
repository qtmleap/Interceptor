//
//  TuberoseTestSupport.swift
//  InterceptorTests
//
//  In-memory dependencies shared by the Tuberose tests.
//

import Foundation
@testable import Interceptor
@testable import Mudmouth
import NetworkExtension
import SwiftData
import XCTest

enum TokenFixture {
    /// Another `signature` stands for a `X-GameWebToken` issued anew.
    static func gameWebToken(signature: String = "YWJj") throws -> String {
        let header: [String: Any] = ["alg": "RS256", "jku": "https://example.invalid/keys", "kid": "fixture", "typ": "JWT"]
        let payload: [String: Any] = [
            "isChildRestricted": false, "aud": "fixture-audience", "exp": 4_102_444_800, "iat": 1_700_000_000,
            "iss": "fixture-issuer", "sub": 123, "jti": "00000000-0000-0000-0000-000000000001", "typ": "JWT",
            "links": ["networkServiceAccount": ["id": "fixture-account"]], "membership": ["active": true],
        ]
        return try [header, payload].map(encode).joined(separator: ".") + ".\(signature)"
    }

    static func encode(_ object: [String: Any]) throws -> String {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func token(host: String, accessToken: String = "stored") throws -> AccessToken {
        try AccessToken(contentId: .SP2, host: host, gtoken: gameWebToken(), accessToken: accessToken)
    }
}

func assertThrowsErrorAsync(
    _ operation: () async throws -> Void,
    verify: (any Error) -> Void = { _ in },
    file: StaticString = #filePath,
    line: UInt = #line,
) async {
    do {
        try await operation()
        XCTFail("Expected an error", file: file, line: line)
    } catch {
        verify(error)
    }
}

/// A VPN whose status the test sets.
@MainActor
final class FakeVPN {
    var status = NEVPNStatus.disconnected
    /// Returned one per read before `status` is used again.
    var pending: [NEVPNStatus] = []
    var disconnectError: (any Error)?
    /// The configuration cannot be read for as long as this is set.
    var isUnavailable = false
    private(set) var reads = 0
    private(set) var connects = 0
    private(set) var disconnects = 0

    var source: VPNStatusSource {
        VPNStatusSource(
            observed: { self.status },
            current: { self.isUnavailable ? .invalid : self.read() },
            query: { self.isUnavailable ? .unavailable : .status(self.read()) },
            lastDisconnectError: { self.disconnectError },
        )
    }

    var waiter: VPNStopWaiter {
        VPNStopWaiter(attempts: 4, sleep: { _ in })
    }

    func connect() {
        connects += 1
        status = .connected
    }

    func disconnect() {
        disconnects += 1
    }

    private func read() -> NEVPNStatus {
        reads += 1
        if !pending.isEmpty { status = pending.removeFirst() }
        return status
    }
}

final class FakeFailures: @unchecked Sendable {
    private let lock = NSLock()
    private var clearCount = 0
    private var mainThreadClearCount = 0
    private var error: (any Error)?
    private var stored: [CaptureFailure] = []
    private var loadError: (any Error)?
    private var hook: (@Sendable (_ clear: Int) -> Void)?

    /// Run by every `clear` with its number, ahead of the outcome, on the thread that clears.
    var onClear: (@Sendable (_ clear: Int) -> Void)? {
        get { lock.withLock { hook } }
        set { lock.withLock { hook = newValue } }
    }

    var recent: [CaptureFailure] {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }

    /// Thrown by `recent` while set.
    var readError: (any Error)? {
        get { lock.withLock { loadError } }
        set { lock.withLock { loadError = newValue } }
    }

    var clears: Int {
        lock.withLock { clearCount }
    }

    var clearsOnMainThread: Int {
        lock.withLock { mainThreadClearCount }
    }

    /// Thrown by `clear` while set.
    var clearError: (any Error)? {
        get { lock.withLock { error } }
        set { lock.withLock { error = newValue } }
    }

    var source: CaptureFailureSource {
        CaptureFailureSource(recent: { [self] in
            try lock.withLock {
                if let loadError { throw loadError }
                return stored
            }
        }, clear: { [self] _ in
            let number = lock.withLock {
                clearCount += 1
                if Thread.isMainThread { mainThreadClearCount += 1 }
                return clearCount
            }
            onClear?(number)
            if let clearError { throw clearError }
        })
    }
}

/// Holds an async call open until the test lets it go.
@MainActor
final class MainActorGate {
    private var waiter: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Void, Never>?

    func wait() async {
        await withCheckedContinuation { continuation in
            waiter = continuation
            observer?.resume()
            observer = nil
        }
    }

    func entered() async {
        guard waiter == nil else { return }
        await withCheckedContinuation { observer = $0 }
    }

    func open() {
        waiter?.resume()
        waiter = nil
    }
}

/// Isolated dependencies for one test. The teardown block keeps the container alive until the test ends.
@MainActor
final class TuberoseFixture {
    let storage = MockTokenStorage()
    let container: ModelContainer
    let consentStore: UserDefaults
    let preferences: UserDefaults
    private let suites = (0 ..< 3).map { _ in "InterceptorTests.\(UUID().uuidString)" }
    /// Stands in for the lock shared with the tunnel.
    let lockURL = URL.temporaryDirectory.appending(path: "store-\(UUID().uuidString).lock")
    /// Stands in for the file that tells the tunnel of an erasure.
    let epochURL = URL.temporaryDirectory.appending(path: "epoch-\(UUID().uuidString).json")
    let pendingRevocations: PendingRevocationStore
    let tokenDeletionJournal = TokenDeletionJournal(
        url: URL.temporaryDirectory.appending(path: "token-deletions-\(UUID().uuidString).plist"),
    )
    let diagnostics = PluginExecutionDiagnosticsStore(
        fileURL: URL.temporaryDirectory.appending(path: "diagnostics-\(UUID().uuidString)/diagnostics.json"),
        flushDelay: 60,
    ).warmed()
    let vpn = FakeVPN()
    /// Stands in for the failures the tunnel keeps in the App Group.
    let failures = FakeFailures()
    /// The open history over `container`, which every `Tuberose` of this fixture goes through.
    private(set) lazy var history = makeHistory()

    var context: ModelContext {
        container.mainContext
    }

    init(testCase: XCTestCase, consented: Bool = true) throws {
        let configuration = ModelConfiguration(isStoredInMemoryOnly: true, groupContainer: .none, cloudKitDatabase: .none)
        container = try ModelContainer(for: RecordGroup.self, Record.self, configurations: configuration)
        consentStore = try XCTUnwrap(UserDefaults(suiteName: suites[0]))
        preferences = try XCTUnwrap(UserDefaults(suiteName: suites[1]))
        pendingRevocations = try PendingRevocationStore(
            fileURL: URL.temporaryDirectory.appending(path: "pending-\(UUID().uuidString).json"),
            defaults: XCTUnwrap(UserDefaults(suiteName: suites[2])),
        )
        if consented { CaptureAuthorization.grant(in: consentStore) }
        testCase.addTeardownBlock { @MainActor in self.removeSuites() }
    }

    func makeTuberose(
        consentStore: UserDefaults? = nil, observeLifecycle: Bool = false,
        requestStop: (@MainActor () async throws -> Void)? = nil,
        isStorageRecoveryActive: @escaping @MainActor () -> Bool = { false }, vpnSource: VPNStatusSource? = nil,
        connect: VPNStart? = nil, notifications: NotificationCenter = .default,
        diagnostics: PluginExecutionDiagnosticsStore? = nil, captureFailures: CaptureFailureSource? = nil,
        tokenStorage: (any TokenStorage)? = nil,
    ) -> Tuberose {
        let history = history
        let tuberose = Tuberose(
            store: SSLProxyingListStore(defaults: preferences),
            storage: tokenStorage ?? storage,
            consentStore: consentStore ?? self.consentStore,
            preferences: preferences,
            pendingRevocations: pendingRevocations,
            diagnostics: diagnostics ?? self.diagnostics,
            vpn: vpnSource ?? vpn.source,
            stopWaiter: vpn.waiter,
            connect: connect ?? { if $0?() != false { self.vpn.connect() } },
            disconnect: { self.vpn.disconnect() },
            requestStop: requestStop,
            isStorageRecoveryActive: isStorageRecoveryActive,
            historyStorage: { history },
            captureFailures: captureFailures ?? failures.source,
            tokenDeletionJournal: tokenDeletionJournal,
            observeLifecycle: observeLifecycle,
            notifications: notifications,
        )
        tuberose.historyLockURL = lockURL
        tuberose.historyEpochURL = epochURL
        return tuberose
    }

    /// `makeTuberose` once the tokens stored before it are shown.
    func makeLoadedTuberose() async -> Tuberose {
        let tuberose = makeTuberose()
        await tuberose.storedTokenLoad?.value
        return tuberose
    }

    /// A history over `container` that never touches the shared store.
    func makeHistory(
        reset: @escaping @MainActor () throws -> Void = {},
        checkVPNStatus: @escaping @MainActor () async -> VPNStatusQueryResult = { .status(.disconnected) },
        erasures: HistoryErasureLedger? = nil,
        onPartialResetFailure: @escaping @MainActor (String) -> Void = { XCTFail("Unexpected partial reset: \($0)") },
        backgroundTasks: BackgroundTaskSource = .live,
    ) -> HistoryStorage {
        HistoryStorage(
            open: { [container] in container },
            reset: { _ in try reset() },
            failures: failures.source,
            onPartialResetFailure: onPartialResetFailure,
            stopCapture: {},
            erasures: erasures ?? makeErasureLedger(),
            backgroundTasks: backgroundTasks,
            checkVPNStatus: checkVPNStatus,
            waiter: vpn.waiter,
        )
    }

    /// The erasures of one launch over the preferences of this fixture.
    func makeErasureLedger() -> HistoryErasureLedger {
        HistoryErasureLedger(marker: HistoryErasureMarker(defaults: preferences))
    }

    /// Mudmouth's preview group is the only public way to build related models. Its host is unique, so rename it.
    @discardableResult
    func insertGroup(configure: ([Record]) throws -> Void) throws -> RecordGroup {
        let group = RecordGroup()
        group.host = "group-\(UUID().uuidString)"
        try configure(group.records)
        context.insert(group)
        try context.save()
        return group
    }

    func insertSplatoon2Record(session: String, capturedAt: Date = .now) throws {
        try insertSessionRecord(host: "app.splatoon2.nintendo.net", cookie: "iksm_session=\(session)", capturedAt: capturedAt)
    }

    /// A request that carries a session cookie and the `X-GameWebToken` signed with `signature`.
    func insertSessionRecord(host: String, cookie: String, signature: String = "YWJj", capturedAt: Date = .now) throws {
        try insertGroup { records in
            let record = try XCTUnwrap(records.first)
            record.capturedAt = capturedAt
            record.request.host = host
            record.request.header = try JSONSerialization.data(withJSONObject: [
                "Cookie": cookie, "X-GameWebToken": TokenFixture.gameWebToken(signature: signature),
            ])
        }
    }

    private func removeSuites() {
        consentStore.removePersistentDomain(forName: suites[0])
        preferences.removePersistentDomain(forName: suites[1])
        try? pendingRevocations.replace([])
        try? FileManager.default.removeItem(at: tokenDeletionJournal.url)
        UserDefaults().removePersistentDomain(forName: suites[2])
    }
}

/// Single looks for assertions, each a read of its own. The app takes one `snapshot` per decision instead.
extension TokenDeletionJournal {
    var entries: Entries {
        if case let .loaded(entries) = load() { entries } else { .damaged }
    }
}

extension TokenDeletionLedger {
    var deletionDates: [String: Date] {
        (try? snapshot().deletionDates) ?? [:]
    }

    var pendingDeletions: Set<String> {
        (try? snapshot().pendingDeletions) ?? Set(Tuberose.tokenHosts)
    }

    var excludedRecordIDs: [String: [String]] {
        (try? snapshot().excludedRecordIDs) ?? [:]
    }

    var deletedDigests: [String: [String]] {
        (try? snapshot().deletedDigests) ?? [:]
    }

    func excludedRecordIDs(forHost host: String) -> [String]? {
        excludedRecordIDs[host]
    }

    func generation(forHost host: String) -> Int {
        (try? snapshot().generation(forHost: host)) ?? 0
    }

    func isDeleted(_ token: AccessToken, forHost host: String) -> Bool {
        (try? snapshot().isDeleted(token, forHost: host)) == true
    }
}

extension XCTestCase {
    /// Another open of the lock file excludes the app just as another process does. Held until the test ends.
    func holdLock(at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(url.path, O_CREAT | O_RDWR, 0o600)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        addTeardownBlock { close(descriptor) }
    }
}
