//
//  AutomationController+FileAccess.swift
//  Interceptor
//
//  Where the app keeps its automation files, and the bounded read of a package the user picks.
//

import AutomationCore
import AutomationRepository
import AutomationRuntime
import Foundation

extension AutomationController {
    nonisolated static func readPackageBytes(at url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true else { throw AutomationInputError.fileUnreadable }
        if let size = values.fileSize, size > Limits.package {
            throw AutomationInputError.fileTooLarge
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var result = Data()
        while let bytes = try handle.read(upToCount: min(65_536, Limits.package + 1 - result.count)), !bytes.isEmpty {
            try Task.checkCancellation()
            result.append(bytes)
            guard result.count <= Limits.package else { throw AutomationInputError.fileTooLarge }
        }
        return result
    }

    // MARK: Stable file location

    private static var testStoreName: String? {
        #if DEBUG
        if let name = ProcessInfo.processInfo.environment["INTERCEPTOR_TEST_AUTOMATION_STORE"], name.hasPrefix("Interceptor.UITests."),
           name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "." || $0 == "-" })
        {
            return name
        }
        #endif
        return nil
    }

    /// `Application Support/Interceptor/Automation/catalog.json`; the store applies backup exclusion and file protection.
    static func defaultStoreURL() -> URL {
        var base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        if let name = testStoreName {
            base.append(path: name, directoryHint: .isDirectory)
        }
        return base.appending(path: "Interceptor/Automation/catalog.json")
    }

    static func live() -> AutomationController {
        let catalogURL = defaultStoreURL()
        let packageCatalogURL = catalogURL.deletingLastPathComponent().appendingPathComponent("PackageCatalog")
        // Opened in the background, so that a migration does not hold up the launch.
        let packageCatalog = DeferredPackageCatalog { try await PackageCatalogDatabase.open(url: packageCatalogURL) }
        return AutomationController(store: AutomationStore(fileURL: catalogURL), client: RepositoryClient(), executor: JavaScriptExecutor(),
                                    defaultRepository: testStoreName == nil ? .official : nil,
                                    packageCatalog: packageCatalog,
                                    installationCoordinator: InstallationCoordinator(catalogURL: catalogURL, activationURL: nil),
                                    installationAvailable: false,
                                    pendingRevocationStore: .shared,
                                    sharedStorage: {
                                        AutomationSharedConfiguration.activationURL()
                                            .map { SharedAutomationStorage(catalogURL: catalogURL, activationURL: $0) }
                                    })
    }
}
