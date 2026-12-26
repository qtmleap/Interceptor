import Foundation

/// Data protection and backup exclusion of the package catalog's directory. It walks the files, so never on the main actor.
enum PackageCatalogFileProtection {
    static func prepareDirectory(_ directory: URL) throws {
        let manager = FileManager.default
        // Protection is requested at creation so the store and its sidecars never exist unprotected.
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: protectionAttributes)
        try protect(directory)
    }

    /// Re-applies protection and backup exclusion to the store, WAL/SHM sidecars and external storage.
    static func protectContents(of directory: URL) throws {
        try protect(directory)
        let manager = FileManager.default
        guard let items = manager.enumerator(at: directory, includingPropertiesForKeys: nil) else { return }
        for case let item as URL in items {
            do {
                try protect(item)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                continue
            }
        }
    }

    private static func protect(_ item: URL) throws {
        var target = item
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try target.setResourceValues(values)
        if let attributes = protectionAttributes {
            try FileManager.default.setAttributes(attributes, ofItemAtPath: item.path)
        }
    }

    private static var protectionAttributes: [FileAttributeKey: Any]? {
        #if os(iOS)
        [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        #else
        nil
        #endif
    }
}
