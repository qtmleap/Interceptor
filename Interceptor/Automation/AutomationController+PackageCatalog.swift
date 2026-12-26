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
        let revision = packageCatalogRevision
        do {
            incomplete = try await packageCatalog.incompleteSnapshots(candidates)
        } catch {
            // Not over a projection that succeeded meanwhile.
            if revision == packageCatalogRevision { packageCatalogError = error }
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
            for snapshot in pending {
                guard !Task.isCancelled, hasCaptureConsent() else { break }
                await backfillPackages(of: snapshot, from: packageCatalog, using: packageSynchronization)
            }
            // A replaced run leaves the handle and the loading state to what replaced it.
            guard generation == backfillGeneration else { return }
            packageBackfillTask = nil
            await schedulePackageBackfill()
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

    private func backfillPackages(of snapshot: VerifiedSnapshot, from database: any PackageCatalogStoring,
                                  using synchronization: PackageCatalogSynchronization) async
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
        guard didStart || failure != nil else { return }
        await refreshCatalog()
        await finishPackageLease(leaseID)
        guard isCurrentPackageSnapshot(snapshot) else { return }
        guard let failure else {
            packageCatalogBackfillErrors.removeValue(forKey: snapshot.url.canonical)
            return
        }
        do {
            let isStored = try await database.isStoredCompletely(snapshot)
            if !isStored, isCurrentPackageSnapshot(snapshot) {
                packageCatalogBackfillErrors[snapshot.url.canonical] = recordPackageFailure(failure)
            }
        } catch { packageCatalogError = error }
    }

    private func admitsPackageBackfill(of snapshot: VerifiedSnapshot) -> Bool {
        !Task.isCancelled && hasCaptureConsent() && isCurrentPackageSnapshot(snapshot)
            && !attemptedPackageBackfills.contains(packageBackfillIdentity(snapshot))
    }

    private func packageBackfillIdentity(_ snapshot: VerifiedSnapshot) -> String {
        snapshot.url.canonical + "|" + snapshot.index.id.uuidString + "|" + snapshot.payloadDigest
    }
}
