import Foundation
import os

enum PendingRevocationStoreError: Error, Equatable {
    /// The list cannot be located, so it is neither empty nor written.
    case sharedContainerUnavailable
}

/// What the pending list says about one revision.
enum PendingRevocationStatus: Sendable, Equatable {
    case allowed
    /// The list was read and names it.
    case confirmedRevoked
    /// It cannot be told now. Nothing may run, though the revision may turn out to be granted still.
    case temporarilyUnavailable
}

enum GrantPublicationError: Error, Equatable {
    /// The publication outlived its lease, so permits may have opened again. Nothing may be committed under it.
    case leaseExpired
}

/// Plugin revisions whose revocation could not be written. The app records them; the tunnel and Auto Connect treat
/// every listed revision as revoked until reconciliation removes it.
struct PendingRevocationStore: Sendable {
    /// Set when the list itself could not be written. The list is then not trustworthy, so everything is blocked.
    static let writeFailedKey = "pendingRevocationWriteFailed"
    private static let recordStampKey = "pendingRevocationRecordStamp"
    private static let grantStampKey = "pendingRevocationGrantStamp"
    /// The publications of grants under way: token to the end of its lease, in seconds since 1970.
    private static let publicationsKey = "pendingRevocationGrantPublications"
    /// With a token and the end of its lease: that lease was found out of range, and stays lapsed should the clock be
    /// set back. A key of its own, as a process that does not publish must not rewrite the leases of the one that does.
    private static let lapsedKeyPrefix = "pendingRevocationLapsedPublication."
    /// How long a publication that never ended, as after a crash, keeps the permits closed.
    static let publicationLease: TimeInterval = 15
    /// The publications this process began: token to the end of its lease on the monotonic clock. Its lock also has
    /// the writers in this process change the leases one at a time. Only the app publishes grants.
    private static let ownLeases = OSAllocatedUnfairLock(initialState: [String: ContinuousClock.Instant]())

    /// `nil` without an App Group container, where nothing can be read or written. Asked on every use, because the
    /// container can become reachable after launch.
    var fileURL: URL? {
        resolveFileURL()
    }

    private let resolveFileURL: @Sendable () -> URL?
    /// App Group defaults, so the tunnel sees the flag. `UserDefaults` is thread-safe but not annotated `Sendable`.
    private nonisolated(unsafe) let defaults: UserDefaults
    /// Wall clock, as the leases are read by another process.
    private let now: @Sendable () -> Date
    /// Bounds this process's own leases, whatever the wall clock is set to.
    private let monotonicNow: @Sendable () -> ContinuousClock.Instant

    init(fileURL: URL, defaults: UserDefaults = UserDefaults(suiteName: AutomationSharedConfiguration.appGroup) ?? .standard,
         now: @escaping @Sendable () -> Date = { Date() },
         monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now })
    {
        self.init(resolvingFileURL: { fileURL }, defaults: defaults, now: now, monotonicNow: monotonicNow)
    }

    init(
        resolvingFileURL: @escaping @Sendable () -> URL?,
        defaults: UserDefaults = UserDefaults(suiteName: AutomationSharedConfiguration.appGroup) ?? .standard,
        now: @escaping @Sendable () -> Date = { Date() },
        monotonicNow: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
    ) {
        resolveFileURL = resolvingFileURL
        self.defaults = defaults
        self.now = now
        self.monotonicNow = monotonicNow
    }

    var hasWriteFailure: Bool {
        defaults.bool(forKey: Self.writeFailedKey)
    }

    /// Only for a caller that has settled every revocation and persisted the result.
    func clearWriteFailure() {
        defaults.removeObject(forKey: Self.writeFailedKey)
        defaults.synchronize()
    }

    /// Changes whenever a revocation is recorded or carried out, or a write fails, and stays changed once that is
    /// settled. Compared across a suspension to notice one that came and went. Reads no file, so the tunnel can also
    /// compare it on an event loop.
    var recordStamp: String? {
        defaults.string(forKey: Self.recordStampKey)
    }

    private func noteRecord() {
        defaults.set(UUID().uuidString, forKey: Self.recordStampKey)
        defaults.synchronize()
    }

    /// What a send permit compares across its suspensions: changes with `recordStamp`, and with every publication of
    /// grants. `nil` while one is under way, when no permit may be issued or honored. Reads no file.
    var permitStamp: String? {
        // Read first, so that a publication beginning in between is still seen.
        let stamp = "\(recordStamp ?? "")/\(defaults.string(forKey: Self.grantStampKey) ?? "")"
        return isGrantPublicationInProgress ? nil : stamp
    }

    var isGrantPublicationInProgress: Bool {
        Self.ownLeases.withLockUnchecked { !heldLeases(own: &$0).leases.isEmpty }
    }

    private var publications: [String: Double] {
        defaults.dictionary(forKey: Self.publicationsKey) as? [String: Double] ?? [:]
    }

    private static func lapsedKey(_ token: String, _ expiry: Double) -> String {
        "\(lapsedKeyPrefix)\(token).\(expiry)"
    }

    /// The leases still held. They are read before the clocks, so that one written meanwhile is not judged by an earlier
    /// time. One found lapsed is marked for every process, for good, and dropped when this process began it. Called
    /// with `ownLeases` locked.
    private func heldLeases(own: inout [String: ContinuousClock.Instant])
        -> (leases: [String: Double], time: TimeInterval, tick: ContinuousClock.Instant)
    {
        let stored = publications
        let time = now().timeIntervalSince1970
        let tick = monotonicNow()
        var leases: [String: Double] = [:]
        var isOwnLapsed = false
        for (token, expiry) in stored {
            let mark = Self.lapsedKey(token, expiry)
            let isMarked = defaults.bool(forKey: mark)
            // An end further ahead than a whole lease was written before the clock was set back, so it has lapsed too.
            if !isMarked, expiry > time, expiry <= time + Self.publicationLease, own[token].map({ tick < $0 }) ?? true {
                leases[token] = expiry
                continue
            }
            if !isMarked {
                defaults.set(true, forKey: mark)
                defaults.synchronize()
            }
            if own.removeValue(forKey: token) != nil {
                isOwnLapsed = true
            }
        }
        if isOwnLapsed {
            save(leases)
        }
        return (leases, time, tick)
    }

    /// Only for the publishing process. A dropped lease takes its mark with it. Called with `ownLeases` locked.
    private func save(_ leases: [String: Double]) {
        let dropped = publications.filter { leases[$0.key] == nil }
        defaults.set(leases, forKey: Self.publicationsKey)
        for (token, expiry) in dropped {
            defaults.removeObject(forKey: Self.lapsedKey(token, expiry))
        }
        defaults.synchronize()
    }

    /// Called right before grants are published: until `endGrantPublication`, or the lease runs out, every permit is
    /// closed, as is every one taken before. Separate from `recordStamp`, as nothing is revoked: Auto Connect is not
    /// called off and no revision is listed.
    func beginGrantPublication() -> UUID {
        let token = UUID()
        // The token before the stamp, so that whoever reads the new stamp also sees the publication.
        Self.ownLeases.withLockUnchecked { own in
            var (leases, time, tick) = heldLeases(own: &own)
            leases[token.uuidString] = time + Self.publicationLease
            own[token.uuidString] = tick + .seconds(Self.publicationLease)
            save(leases)
        }
        noteGrantStamp()
        return token
    }

    /// Asked right before what `token` publishes is committed, as its writer may have been suspended past the lease.
    /// Renews a lease still held, and closes every permit taken before. Throws once it has lapsed, and from then on.
    func verifyGrantPublicationLease(_ token: UUID) throws {
        try Self.ownLeases.withLockUnchecked { own in
            var (leases, time, tick) = heldLeases(own: &own)
            guard own[token.uuidString] != nil, leases[token.uuidString] != nil else {
                own[token.uuidString] = nil
                throw GrantPublicationError.leaseExpired
            }
            leases[token.uuidString] = time + Self.publicationLease
            own[token.uuidString] = tick + .seconds(Self.publicationLease)
            save(leases)
            // The token before the stamp, as when the publication began.
            noteGrantStamp()
        }
    }

    /// Called right after, also when the publication failed. Ends that publication only, not an overlapping one.
    func endGrantPublication(_ token: UUID?) {
        guard let token else { return }
        // The stamp before the token, so that no permit is issued in between with the stamp of the publication.
        noteGrantStamp()
        Self.ownLeases.withLockUnchecked { own in
            own[token.uuidString] = nil
            var leases = heldLeases(own: &own).leases
            leases[token.uuidString] = nil
            save(leases)
        }
    }

    private func noteGrantStamp() {
        defaults.set(UUID().uuidString, forKey: Self.grantStampKey)
        defaults.synchronize()
    }

    static var shared: PendingRevocationStore {
        PendingRevocationStore(resolvingFileURL: {
            AutomationSharedConfiguration.activationURL()?.deletingLastPathComponent().appending(path: "pending-revocations.json")
        })
    }

    /// Fails closed: an unreadable or unreachable list is not an empty one.
    var hasPending: Bool {
        hasWriteFailure || (try? load())?.isEmpty != true
    }

    /// Fails closed, like `hasPending`.
    func blocks(_ id: String) -> Bool {
        status(for: id) != .allowed
    }

    func status(for id: String) -> PendingRevocationStatus {
        // The flag is read after the list, so that a write failing in between is still seen. After one the list is not
        // trustworthy, what it names included: a removal that failed leaves its entry behind.
        guard let listed = try? load(), !hasWriteFailure else { return .temporarilyUnavailable }
        return listed.contains(id) ? .confirmedRevoked : .allowed
    }

    /// Empty only when the container is there and holds no list. Throws when the container is unavailable, or the file
    /// cannot be read or decoded.
    func load() throws -> Set<String> {
        try load(from: fileURL)
    }

    private func load(from fileURL: URL?) throws -> Set<String> {
        guard let fileURL else { throw PendingRevocationStoreError.sharedContainerUnavailable }
        do {
            return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: fileURL))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    func insert(_ id: String) throws {
        noteRecord()
        try flaggingFailure {
            // Read and written at one location, so a list that just became reachable is never overwritten unread.
            let url = fileURL
            var ids = try load(from: url)
            guard ids.insert(id).inserted else { return }
            try write(ids, to: url)
            // Again, for whoever took the stamp before the list could be read.
            noteRecord()
        }
    }

    /// Also called for a revocation that succeeded at once, which is how the tunnel hears of it before reading the grants.
    func remove(_ id: String) throws {
        noteRecord()
        try flaggingFailure {
            // Read and written at one location, so a list that just became reachable is never overwritten unread.
            let url = fileURL
            var ids = try load(from: url)
            guard ids.remove(id) != nil else { return }
            try write(ids, to: url)
        }
    }

    func replace(_ ids: Set<String>) throws {
        if !ids.isEmpty { noteRecord() }
        try flaggingFailure { try write(ids, to: fileURL) }
        if !ids.isEmpty { noteRecord() }
    }

    private func flaggingFailure(_ operation: () throws -> Void) throws {
        do {
            try operation()
        } catch {
            defaults.set(true, forKey: Self.writeFailedKey)
            noteRecord()
            throw error
        }
    }

    /// Atomic, so the tunnel never reads a partial list.
    private func write(_ ids: Set<String>, to fileURL: URL?) throws {
        guard let fileURL else { throw PendingRevocationStoreError.sharedContainerUnavailable }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try JSONEncoder().encode(ids.sorted()).write(to: fileURL, options: options)
    }
}
