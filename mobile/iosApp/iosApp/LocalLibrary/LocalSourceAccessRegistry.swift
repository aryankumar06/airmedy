import Foundation
import OSLog

extension Log {
    static let localLibrary = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Airmedy", category: "LocalLibrary")
}

/// Keeps security-scoped access open for user-selected folders across scanning and playback.
final class LocalSourceAccessRegistry: @unchecked Sendable {
    static let shared = LocalSourceAccessRegistry()

    private let lock = NSLock()
    private var activeFolders: [String: URL] = [:]
    private let documentsProvider: @Sendable () -> URL?

    init(documentsProvider: @escaping @Sendable () -> URL? = {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
    }) {
        self.documentsProvider = documentsProvider
    }

    func documentsDirectory() -> URL? {
        guard let url = documentsProvider() else { return nil }
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    func register(sourceID: String, url: URL, startSecurityScope: Bool = true) {
        if startSecurityScope {
            _ = url.startAccessingSecurityScopedResource()
        }
        let previous: URL? = lock.withLock {
            let old = activeFolders[sourceID]
            activeFolders[sourceID] = url
            return old
        }
        if let previous, previous != url {
            previous.stopAccessingSecurityScopedResource()
        }
    }

    func unregister(sourceID: String) {
        let removed: URL? = lock.withLock {
            activeFolders.removeValue(forKey: sourceID)
        }
        removed?.stopAccessingSecurityScopedResource()
    }

    func unregisterAll() {
        let urls: [URL] = lock.withLock {
            let values = Array(activeFolders.values)
            activeFolders.removeAll()
            return values
        }
        for url in urls {
            url.stopAccessingSecurityScopedResource()
        }
    }

    func rootURL(for sourceID: String) -> URL? {
        if sourceID == IOSLibrarySyncStore.documentsSourceID {
            return documentsDirectory()
        }
        return lock.withLock { activeFolders[sourceID] }
    }

    func allFolderRoots() -> [(sourceID: String, url: URL)] {
        lock.withLock {
            activeFolders.map { (sourceID: $0.key, url: $0.value) }.sorted { $0.sourceID < $1.sourceID }
        }
    }

    func resolveURL(sourceID: String, relativePath: String) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.hasPrefix("/") else { return nil }
        let components = trimmed.split(separator: "/")
        guard !components.contains(".."), !components.contains(".") else { return nil }
        guard let root = rootURL(for: sourceID) else { return nil }
        return components.reduce(root) { partial, segment in
            partial.appendingPathComponent(String(segment), isDirectory: false)
        }
    }

    /// Returns `(sourceID, relativePath)` if `url` already lies inside `Documents/` or a watched folder.
    func containment(for url: URL) -> (sourceID: String, relativePath: String)? {
        let candidate = url.resolvingSymlinksInPath().standardizedFileURL
        if let docs = documentsDirectory()?.resolvingSymlinksInPath().standardizedFileURL,
           let relative = relativeSubpath(of: candidate, inside: docs) {
            return (IOSLibrarySyncStore.documentsSourceID, relative)
        }
        for (sourceID, root) in allFolderRoots() {
            let normalizedRoot = root.resolvingSymlinksInPath().standardizedFileURL
            if let relative = relativeSubpath(of: candidate, inside: normalizedRoot) {
                return (sourceID, relative)
            }
        }
        return nil
    }

    func relativeSubpath(of fileURL: URL, inside rootURL: URL) -> String? {
        let rootComponents = rootURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        let fileComponents = fileURL.resolvingSymlinksInPath().standardizedFileURL.pathComponents
        guard fileComponents.count > rootComponents.count,
              Array(fileComponents.prefix(rootComponents.count)) == rootComponents else {
            return nil
        }
        return fileComponents.dropFirst(rootComponents.count).joined(separator: "/")
    }
}
