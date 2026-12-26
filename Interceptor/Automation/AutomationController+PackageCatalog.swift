import AutomationCore
import Foundation

/// Opening the package database again, and fetching the packages it does not hold yet.
extension AutomationController {
    /// Why the package database could not be opened, which `retryPackageCatalog` tries again.
    var packageCatalogOpenError: (any Error)? {
        packageCatalog?.openError
    }

    /// Opens the package database again after a failed open, then projects the sources onto it. Does nothing otherwise.
    func retryPackageCatalog() async {
        guard let packageCatalog, packageCatalog.openError != nil else { return }
        do {
            try await packageCatalog.retryOpen()
        } catch {
            packageCatalogError = error
            return
        }
        // What was tried against the store that did not open is tried again.
        attemptedPackageBackfills.removeAll()
        packageCatalogBackfillErrors.removeAll()
        actionError = nil
        guard await refreshCatalog() else { return }
        do {
            try await bootstrapDefaultRepository()
        } catch is CancellationError {
            // Nothing was committed.
        } catch {
            actionError = error
        }
    }

    /// An explicit Refresh, which also opens the package database again if it did not open.
    func refreshCatalogRetryingOpen() async {
        await retryPackageCatalog()
        await refreshCatalog()
    }

    /// Backfills the visible sources whose packages are not all stored. Returns once that is known, which takes a read
    /// off the main actor; the downloads go on in `packageBackfillTask`.
    func schedulePackageBackfill() async {
        guard hasCaptureConsent(), !Task.isCancelled, automaticPackageBackfill,
              let packageCatalog, let packageSynchronization, packageBackfillTask == nil
        else { return }
        let candidates = repositories.compactMap(\.snapshot).filter {
            !attemptedPackageBackfills.contains(packageBackfillIdentity($0))
        }
        guard !candidates.isEmpty else { return }
        let incomplete: [VerifiedSnapshot]
        let (revision, scheduledGeneration) = (packageCatalogRevision, backfillGeneration)
        do {
            incomplete = try await packageCatalog.incompleteSnapshots(candidates)
        } catch {
            // Not over a projection that succeeded meanwhile, nor once the read was withdrawn.
            if revision == packageCatalogRevision, scheduledGeneration == backfillGeneration,
               hasCaptureConsent(), !Task.isCancelled
            {
                packageCatalogError = error
            }
            return
        }
        // Consent, the sources and another caller may have moved on during the read.
        let pending = incomplete.filter {
            isCurrentPackageSnapshot($0) && !attemptedPackageBackfills.contains(packageBackfillIdentity($0))
        }
        guard hasCaptureConsent(), !Task.isCancelled, packageBackfillTask == nil, !pending.isEmpty else { return }
        isBackfillingPackages = true
        backfillGeneration += 1
        let generation = backfillGeneration
        packageBackfillTask = Task { [weak self] in
            guard let self else { return }
            var isInterrupted = false
            for snapshot in pending {
                guard isCurrentBackfill(generation) else { break }
                isInterrupted = await !backfillPackages(
                    of: snapshot, generation: generation, from: packageCatalog, using: packageSynchronization,
                )
                if isInterrupted { break }
            }
            // A replaced run leaves the handle and the loading state to what replaced it.
            guard generation == backfillGeneration else { return }
            packageBackfillTask = nil
            // An interrupted run is not started again at once, which could repeat what interrupted it without end.
            if !isInterrupted { await schedulePackageBackfill() }
            if packageBackfillTask == nil, generation == backfillGeneration { isBackfillingPackages = false }
        }
    }

    /// The cancelled run may still be finishing, and no longer owns the handle or the loading state.
    func cancelPackageBackfill() {
        backfillGeneration += 1
        packageBackfillTask?.cancel()
        packageBackfillTask = nil
        isBackfillingPackages = false
    }

    /// Whether the run of `generation` may still go on and report what happened.
    private func isCurrentBackfill(_ generation: UInt64) -> Bool {
        generation == backfillGeneration && !Task.isCancelled && hasCaptureConsent()
    }

    /// Returns `false` when the attempt was cut short, which leaves the snapshot to be tried again.
    private func backfillPackages(of snapshot: VerifiedSnapshot, generation: UInt64,
                                  from database: any PackageCatalogStoring,
                                  using synchronization: PackageCatalogSynchronization) async -> Bool
    {
        let leaseID = UUID()
        var failure: Error?
        var didStart = false
        do {
            try await synchronization.stage(snapshot, installed: scripts, leaseID: leaseID) {
                guard self.admitsPackageBackfill(of: snapshot) else { return false }
                do { if try await database.isStoredCompletely(snapshot) { return false } }
                catch { throw PackageCatalogStorageFailure(underlying: error) }
                // Asked again: the read suspended.
                guard self.admitsPackageBackfill(of: snapshot) else { return false }
                self.attemptedPackageBackfills.insert(self.packageBackfillIdentity(snapshot))
                didStart = true
                return true
            }
        } catch { failure = error }
        guard didStart || failure != nil else { return true }
        let isCancellation = failure is CancellationError
        // Released once at most, as a later run may have marked the snapshot again.
        var isHeld = didStart
        func releaseAttempt() {
            guard isHeld else { return }
            isHeld = false
            releasePackageBackfillAttempt(of: snapshot, generation: generation)
        }
        // Before anything suspends, so that the run which replaced this one can take the snapshot up.
        if isCancellation || !isCurrentBackfill(generation) { releaseAttempt() }
        await refreshCatalog()
        await finishPackageLease(leaseID)
        guard isCurrentPackageSnapshot(snapshot) else { return !isCancellation }
        guard let failure else {
            packageCatalogBackfillErrors.removeValue(forKey: snapshot.url.canonical)
            return true
        }
        guard !isCancellation else { return false }
        do {
            let isStored = try await database.isStoredCompletely(snapshot)
            // Asked again: the reads and writes above suspended.
            guard isCurrentBackfill(generation) else {
                if !isStored { releaseAttempt() }
                return false
            }
            if !isStored, isCurrentPackageSnapshot(snapshot) {
                packageCatalogBackfillErrors[snapshot.url.canonical] = recordPackageFailure(failure)
            }
        } catch {
            guard isCurrentBackfill(generation) else {
                releaseAttempt()
                return false
            }
            packageCatalogError = error
        }
        return true
    }

    /// Forgets an attempt that was cut short, so that it is made again, also once consent returns.
    private func releasePackageBackfillAttempt(of snapshot: VerifiedSnapshot, generation: UInt64) {
        attemptedPackageBackfills.remove(packageBackfillIdentity(snapshot))
        // A run that started while this one was finishing may have passed the snapshot over. Not from this task,
        // which may be cancelled.
        guard generation != backfillGeneration else { return }
        Task { [weak self] in await self?.schedulePackageBackfill() }
    }

    private func admitsPackageBackfill(of snapshot: VerifiedSnapshot) -> Bool {
        !Task.isCancelled && hasCaptureConsent() && isCurrentPackageSnapshot(snapshot)
            && !attemptedPackageBackfills.contains(packageBackfillIdentity(snapshot))
    }

    private func packageBackfillIdentity(_ snapshot: VerifiedSnapshot) -> String {
        snapshot.url.canonical + "|" + snapshot.index.id.uuidString + "|" + snapshot.payloadDigest
    }
}
