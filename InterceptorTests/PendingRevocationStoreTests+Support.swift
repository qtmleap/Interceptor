//
//  PendingRevocationStoreTests+Support.swift
//  InterceptorTests
//
//  Doubles for what the controller does around a grant change.
//

@testable import AutomationCore
import Foundation
@testable import Interceptor
import UIKit
import XCTest

/// The background tasks begun and not ended.
@MainActor
final class BackgroundTaskLog {
    private(set) var open = Set<Int>()
    private var last = 0
    private var expirations: [Int: @MainActor @Sendable () -> Void] = [:]

    /// As UIKit does when the time runs out.
    func expire() {
        for (identifier, expiration) in expirations where open.contains(identifier) {
            expiration()
        }
    }

    var source: BackgroundTaskSource {
        BackgroundTaskSource(
            begin: { [self] _, expiration in
                last += 1
                expirations[last] = expiration
                open.insert(last)
                return UIBackgroundTaskIdentifier(rawValue: last)
            },
            end: { [self] in open.remove($0.rawValue) },
        )
    }
}

/// Holds the first synchronization after `hold` until released. It stores nothing.
@MainActor
final class HeldPackageCatalog: PackageCatalogStoring {
    let held = XCTestExpectation(description: "synchronizing the catalog")
    private var isHolding = false
    private var waiter: CheckedContinuation<Void, Never>?

    func hold() {
        isHolding = true
    }

    func release() {
        isHolding = false
        waiter?.resume()
        waiter = nil
    }

    func synchronize(visible _: [RepositoryRecord], installed _: [InstalledRevision], receipt _: UInt64) async throws {
        guard isHolding else { return }
        isHolding = false
        held.fulfill()
        await withCheckedContinuation { waiter = $0 }
    }

    func stage(_: VerifiedSnapshot, packages _: [PluginPackage], leaseID _: UUID) async throws {}
    func finish(leaseID _: UUID, visible _: [RepositoryRecord]) async throws {}
    func rows(visible _: [RepositoryRecord], installed _: [InstalledRevision], query _: String, source _: String?,
              category _: PackageCatalogCategoryFilter) throws -> [PackageCatalogRow] { [] }
    func categories(in _: RepositoryRecord) throws -> [PackageCatalogCategory] { [] }
    func detail(in _: RepositoryRecord, entryID _: UUID) throws -> PluginPackagePresentation? { nil }
    func packageBytes(in _: RepositoryRecord, entry _: IndexEntry) throws -> Data? { nil }
    func reusableBytes(sha256 _: String) throws -> Data? { nil }
    func isComplete(_: VerifiedSnapshot) throws -> Bool { true }
}

@MainActor
final class StopLog {
    struct Entry: Equatable {
        let isUnderLease: Bool
        let isBlocked: Bool
    }

    var entries: [Entry] = []
}

/// Fails every deactivation, and then holds the next read of the state until released. Or, when holding the
/// deactivation or the deletion, holds that until released and then carries it out.
final class InterruptedRevocation: InstallationCoordinating, @unchecked Sendable {
    let refreshing = XCTestExpectation(description: "reading the state again")
    let deactivating = XCTestExpectation(description: "deactivating")
    let deleting = XCTestExpectation(description: "deleting")
    private let isHoldingDeactivation: Bool
    private let isHoldingDeletion: Bool
    private let base: InstallationCoordinator
    private let lock = NSLock()
    private var isArmed = false
    private let resumed = DispatchSemaphore(value: 0)

    init(base: InstallationCoordinator, isHoldingDeactivation: Bool = false, isHoldingDeletion: Bool = false) {
        self.base = base
        self.isHoldingDeactivation = isHoldingDeactivation
        self.isHoldingDeletion = isHoldingDeletion
    }

    func release() {
        resumed.signal()
    }

    func state() throws -> InstallationState {
        let isHeld = lock.withLock {
            defer { isArmed = false }
            return isArmed
        }
        if isHeld {
            refreshing.fulfill()
            // Bounded, so that a failure cannot hang.
            _ = resumed.wait(timeout: .now() + 10)
        }
        return try base.state()
    }

    func deactivate(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        if isHoldingDeactivation {
            deactivating.fulfill()
            _ = resumed.wait(timeout: .now() + 10)
            return try base.deactivate(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration)
        }
        lock.withLock { isArmed = true }
        throw AutomationError.saveFailed
    }

    func batch(_ requests: [InstallationRequest], expectedSelectionGeneration: UUID, now: Date) throws -> InstallationState {
        try base.batch(requests, expectedSelectionGeneration: expectedSelectionGeneration, now: now)
    }

    func importLocal(_ bytes: Data, operation: InstallationOperation, expectedSelectionGeneration: UUID) throws -> InstallationState {
        try base.importLocal(bytes, operation: operation, expectedSelectionGeneration: expectedSelectionGeneration)
    }

    func activate(revisionID: String, expectedSelectionGeneration: UUID, approval: InstallationApproval,
                  captureConsent: @Sendable () -> Bool) throws -> InstallationState
    {
        try base.activate(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration,
                          approval: approval, captureConsent: captureConsent)
    }

    func delete(revisionID: String, expectedSelectionGeneration: UUID) throws -> InstallationState {
        if isHoldingDeletion {
            deleting.fulfill()
            _ = resumed.wait(timeout: .now() + 10)
        }
        return try base.delete(revisionID: revisionID, expectedSelectionGeneration: expectedSelectionGeneration)
    }

    func update(_ request: InstallationRequest, baseRevisionID: String, expectedSelectionGeneration: UUID,
                approval: InstallationApproval?, now: Date, captureConsent: @Sendable () -> Bool) throws -> InstallationState
    {
        try base.update(request, baseRevisionID: baseRevisionID, expectedSelectionGeneration: expectedSelectionGeneration,
                        approval: approval, now: now, captureConsent: captureConsent)
    }
}
