import AutomationCore
import Foundation
import Observation

/// The Refresh of the sources the user asked for. The controller owns it, so that withdrawing consent ends it.
@MainActor @Observable
final class SourceRefresh {
    fileprivate(set) var isRunning = false
    /// By canonical source URL, or `catalog` and `default` for what is not one source's.
    fileprivate(set) var errors: [String: Error] = [:]
    @ObservationIgnored fileprivate var task: Task<Void, Never>?
}

extension AutomationController {
    /// Refreshes every visible source. A call while that runs joins it.
    func refreshSources() async {
        if let running = sourceRefresh.task { return await running.value }
        sourceRefresh.isRunning = true
        sourceRefresh.errors = [:]
        let task = Task {
            await performSourceRefresh()
            // A cancelled run was let go of already, and another may have taken its place.
            guard !Task.isCancelled else { return }
            sourceRefresh.task = nil
            sourceRefresh.isRunning = false
        }
        sourceRefresh.task = task
        await task.value
    }

    /// The cancelled run may still be finishing, and publishes nothing from here on.
    func cancelSourceRefresh() {
        sourceRefresh.task?.cancel()
        sourceRefresh.task = nil
        sourceRefresh.isRunning = false
    }

    /// Explicit Sources refresh may retry an unavailable first-run publisher; tombstones remain final.
    func retryDefaultRepository() async throws {
        guard await refreshCatalog() else {
            throw storeError ?? installationError ?? AutomationInputError.storeUnavailable
        }
        try await bootstrapDefaultRepository()
    }

    /// Asked after every suspension: consent can be gone with or without a cancellation.
    private var admitsSourceRefresh: Bool {
        !Task.isCancelled && hasCaptureConsent()
    }

    private func performSourceRefresh() async {
        guard !Task.isCancelled else { return }
        await refreshCatalogRetryingOpen()
        guard admitsSourceRefresh else { return }
        if let error = storeError { sourceRefresh.errors["catalog"] = error; return }
        let records = repositories
        do { try await retryDefaultRepository() }
        catch is CancellationError { return }
        catch {
            guard admitsSourceRefresh else { return }
            sourceRefresh.errors["default"] = error
        }
        for record in records {
            guard admitsSourceRefresh, await refreshSource(record) else { return }
        }
        guard admitsSourceRefresh else { return }
        await refreshCatalog()
    }

    /// `false` once the run is over.
    private func refreshSource(_ record: RepositoryRecord) async -> Bool {
        do {
            let snapshot = try await client.preview(url: record.url, now: now)
            guard admitsSourceRefresh else { return false }
            _ = try await refreshRepository(snapshot, expectedGeneration: record.generation)
        } catch is CancellationError {
            return false
        } catch {
            // A cancelled transfer does not always say so.
            guard admitsSourceRefresh else { return false }
            sourceRefresh.errors[record.url.canonical] = error
        }
        return true
    }
}
