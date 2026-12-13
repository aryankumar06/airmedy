import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class LocalLibraryManager {
    private(set) var sources: [LocalFolderSource] = []
    private(set) var localTrackCount = 0
    private(set) var isScanning = false
    private(set) var lastScannedAt: Date?
    var errorMessage: String?

    @ObservationIgnored private let store: IOSLibrarySyncStore?
    @ObservationIgnored private let registry: LocalSourceAccessRegistry
    @ObservationIgnored private let onLibraryChanged: @MainActor () -> Void
    @ObservationIgnored private var scanTask: Task<Void, Never>?

    init(
        store: IOSLibrarySyncStore?,
        registry: LocalSourceAccessRegistry = .shared,
        onLibraryChanged: @escaping @MainActor () -> Void
    ) {
        self.store = store
        self.registry = registry
        self.onLibraryChanged = onLibraryChanged
        restoreSavedBookmarks()
        refreshSourcesState()
    }

    /// Resolves persisted folder bookmarks immediately so restored playback items have read access at startup.
    private func restoreSavedBookmarks() {
        guard let store else { return }
        _ = registry.documentsDirectory()
        do {
            for entry in try store.loadLocalSources() {
                var isStale = false
                do {
                    let url = try URL(
                        resolvingBookmarkData: entry.bookmarkData,
                        options: [],
                        relativeTo: nil,
                        bookmarkDataIsStale: &isStale
                    )
                    registry.register(sourceID: entry.sourceID, url: url, startSecurityScope: true)
                    if isStale, let refreshed = try? url.bookmarkData(
                        options: .minimalBookmark,
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    ) {
                        try? store.updateLocalSourceBookmark(sourceID: entry.sourceID, bookmarkData: refreshed)
                    }
                } catch {
                    Log.localLibrary.error("Unable to resolve local folder bookmark \(entry.displayName, privacy: .public): \(String(describing: error))")
                }
            }
        } catch {
            Log.localLibrary.error("Unable to load local folder bookmarks: \(String(describing: error))")
        }
    }

    func refreshSourcesState() {
        guard let store else {
            sources = []
            localTrackCount = 0
            return
        }
        let counts = (try? store.localSourceTrackCounts()) ?? [:]
        let docsCount = counts[IOSLibrarySyncStore.documentsSourceID] ?? 0
        var items: [LocalFolderSource] = [
            LocalFolderSource(
                id: IOSLibrarySyncStore.documentsSourceID,
                displayName: String(localized: "local_source_documents"),
                trackCount: docsCount,
                isBuiltIn: true,
                isAccessible: registry.documentsDirectory() != nil
            )
        ]
        if let saved = try? store.loadLocalSources() {
            for entry in saved {
                items.append(LocalFolderSource(
                    id: entry.sourceID,
                    displayName: entry.displayName,
                    trackCount: counts[entry.sourceID] ?? 0,
                    isBuiltIn: false,
                    isAccessible: registry.rootURL(for: entry.sourceID) != nil
                ))
            }
        }
        sources = items
        localTrackCount = (try? store.localTrackCount()) ?? 0
    }

    func rescan() {
        guard let store else { return }
        scanTask?.cancel()
        isScanning = true
        errorMessage = nil
        scanTask = Task {
            do {
                let result = try await Self.performScan(store: store, registry: registry)
                guard !Task.isCancelled else { return }
                lastScannedAt = Date()
                refreshSourcesState()
                if result.addedOrUpdated > 0 || result.removed > 0 {
                    onLibraryChanged()
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
                Log.localLibrary.error("Local library scan failed: \(String(describing: error))")
            }
            isScanning = false
        }
    }

    /// Runs a scan and waits for completion, used when opening or importing files directly.
    @discardableResult
    func rescanAndWait() async -> LocalScanResult? {
        guard let store else { return nil }
        scanTask?.cancel()
        isScanning = true
        errorMessage = nil
        defer { isScanning = false }
        do {
            let result = try await Self.performScan(store: store, registry: registry)
            lastScannedAt = Date()
            refreshSourcesState()
            if result.addedOrUpdated > 0 || result.removed > 0 {
                onLibraryChanged()
            }
            return result
        } catch is CancellationError {
            return nil
        } catch {
            errorMessage = error.localizedDescription
            Log.localLibrary.error("Local library scan failed: \(String(describing: error))")
            return nil
        }
    }

    func addFolder(url: URL) {
        guard let store else { return }
        errorMessage = nil
        let accessed = url.startAccessingSecurityScopedResource()
        let standardized = url.resolvingSymlinksInPath().standardizedFileURL

        if let docs = registry.documentsDirectory()?.resolvingSymlinksInPath().standardizedFileURL,
           standardized == docs || registry.relativeSubpath(of: standardized, inside: docs) != nil {
            if accessed { url.stopAccessingSecurityScopedResource() }
            rescan()
            return
        }

        for existing in registry.allFolderRoots() {
            let existingURL = existing.url.resolvingSymlinksInPath().standardizedFileURL
            if existingURL == standardized {
                if accessed { url.stopAccessingSecurityScopedResource() }
                rescan()
                return
            }
        }

        do {
            let bookmark = try url.bookmarkData(
                options: .minimalBookmark,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            let sourceID = "folder:\(UUID().uuidString.lowercased())"
            let name = url.lastPathComponent.isEmpty ? String(localized: "local_source_folder_fallback") : url.lastPathComponent
            try store.saveLocalSource(sourceID: sourceID, kind: "folder", displayName: name, bookmarkData: bookmark)
            registry.register(sourceID: sourceID, url: url, startSecurityScope: false)
            refreshSourcesState()
            rescan()
        } catch {
            if accessed { url.stopAccessingSecurityScopedResource() }
            errorMessage = error.localizedDescription
            Log.localLibrary.error("Unable to add folder \(url.path, privacy: .public): \(String(describing: error))")
        }
    }

    func removeFolder(sourceID: String) {
        guard sourceID != IOSLibrarySyncStore.documentsSourceID, let store else { return }
        do {
            try store.removeLocalSource(sourceID: sourceID)
            registry.unregister(sourceID: sourceID)
            refreshSourcesState()
            onLibraryChanged()
        } catch {
            errorMessage = error.localizedDescription
            Log.localLibrary.error("Unable to remove folder \(sourceID, privacy: .public): \(String(describing: error))")
        }
    }

    @discardableResult
    func importAudioFiles(urls: [URL]) async -> [String] {
        guard !urls.isEmpty else { return [] }
        errorMessage = nil
        var targets: [(sourceID: String, relativePath: String)] = []

        for url in urls {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }
            guard LocalAudioMetadata.isSupportedAudioFile(url) else { continue }
            if let existing = registry.containment(for: url) {
                targets.append(existing)
                continue
            }
            if let copied = copyIntoImportedDirectory(url: url) {
                targets.append(copied)
            }
        }

        guard !targets.isEmpty else { return [] }
        await rescanAndWait()
        return targets.map { LocalAudioMetadata.stableTrackID(sourceID: $0.sourceID, relativePath: $0.relativePath) }
    }

    private func copyIntoImportedDirectory(url: URL) -> (sourceID: String, relativePath: String)? {
        guard let docs = registry.documentsDirectory() else { return nil }
        let importedDir = docs.appendingPathComponent("Imported", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: importedDir, withIntermediateDirectories: true)
            let sourceDigest = try? fileSHA256(url)
            let fileName = url.lastPathComponent
            let base = url.deletingPathExtension().lastPathComponent
            let ext = url.pathExtension

            var candidate = importedDir.appendingPathComponent(fileName)
            var suffix = 2
            while FileManager.default.fileExists(atPath: candidate.path) {
                if let sourceDigest, let existingDigest = try? fileSHA256(candidate), sourceDigest == existingDigest {
                    let relative = "Imported/\(candidate.lastPathComponent)"
                    return (IOSLibrarySyncStore.documentsSourceID, relative)
                }
                let nextName = ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)"
                candidate = importedDir.appendingPathComponent(nextName)
                suffix += 1
            }

            try FileManager.default.copyItem(at: url, to: candidate)
            let relative = "Imported/\(candidate.lastPathComponent)"
            return (IOSLibrarySyncStore.documentsSourceID, relative)
        } catch {
            errorMessage = error.localizedDescription
            Log.localLibrary.error("Unable to import \(url.lastPathComponent, privacy: .public): \(String(describing: error))")
            return nil
        }
    }

    private func fileSHA256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    @concurrent
    private static func performScan(store: IOSLibrarySyncStore, registry: LocalSourceAccessRegistry) async throws -> LocalScanResult {
        var roots: [(sourceID: String, url: URL)] = []
        if let docs = registry.documentsDirectory() {
            roots.append((IOSLibrarySyncStore.documentsSourceID, docs))
        }
        roots.append(contentsOf: registry.allFolderRoots())

        var scannedSourceIDs: Set<String> = []
        var upserts: [LocalAudioMetadata.ExtractedTrack] = []
        var retainedIDs: Set<String> = []
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        for (sourceID, rootURL) in roots {
            try Task.checkCancellation()
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: rootURL.path, isDirectory: &isDirectory),
                  isDirectory.boolValue else {
                continue
            }
            scannedSourceIDs.insert(sourceID)
            let existing = try store.existingLocalFingerprints(for: sourceID)
            let discoveredFiles = enumerateAudioFiles(in: rootURL, skipInbox: sourceID == IOSLibrarySyncStore.documentsSourceID)

            for fileURL in discoveredFiles {
                try Task.checkCancellation()
                guard let relativePath = registry.relativeSubpath(of: fileURL, inside: rootURL) else { continue }
                let resourceKeys: Set<URLResourceKey> = [
                    .fileSizeKey, .contentModificationDateKey, .creationDateKey,
                    .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey
                ]
                let values = try? fileURL.resourceValues(forKeys: resourceKeys)
                if values?.isUbiquitousItem == true,
                   values?.ubiquitousItemDownloadingStatus == .notDownloaded {
                    continue
                }
                let fileSize = Int64(values?.fileSize ?? 0)
                let modifiedAtMs = Int64(((values?.contentModificationDate ?? Date()).timeIntervalSince1970 * 1000).rounded())

                if let cached = existing[relativePath],
                   cached.fileSize == fileSize,
                   cached.modifiedAtMs == modifiedAtMs,
                   cached.artworkPath == nil || store.cachedPath(cached.artworkPath) != nil {
                    retainedIDs.insert(cached.trackID)
                    continue
                }

                let createdDate = values?.creationDate ?? values?.contentModificationDate ?? Date()
                let createdAt = isoFormatter.string(from: createdDate)
                if let extracted = LocalAudioMetadata.extract(
                    from: fileURL,
                    sourceID: sourceID,
                    relativePath: relativePath,
                    fileSize: fileSize,
                    modifiedAtMs: modifiedAtMs,
                    createdAt: createdAt
                ) {
                    retainedIDs.insert(extracted.trackID)
                    upserts.append(extracted)
                }
            }
        }

        return try store.applyLocalScan(
            scannedSourceIDs: scannedSourceIDs,
            upserts: upserts,
            retainedTrackIDs: retainedIDs
        )
    }

    private nonisolated static func enumerateAudioFiles(in rootURL: URL, skipInbox: Bool) -> [URL] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        var results: [URL] = []
        let inboxURL = skipInbox ? rootURL.appendingPathComponent("Inbox", isDirectory: true).standardizedFileURL : nil
        for case let fileURL as URL in enumerator {
            if let inboxURL, fileURL.standardizedFileURL == inboxURL {
                enumerator.skipDescendants()
                continue
            }
            let values = try? fileURL.resourceValues(forKeys: Set(keys))
            guard values?.isDirectory != true else { continue }
            if LocalAudioMetadata.isSupportedAudioFile(fileURL) {
                results.append(fileURL)
            }
        }
        return results
    }
}
