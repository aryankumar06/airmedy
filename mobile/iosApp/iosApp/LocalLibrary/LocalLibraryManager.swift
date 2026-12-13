import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
final class LocalLibraryManager {
    typealias ArtworkFetcher = @Sendable (_ title: String, _ artists: String) async -> Data?
    typealias AudioAnalyzer = @Sendable (_ url: URL) async -> LocalAudioAnalyzer.RawResult?

    private(set) var sources: [LocalFolderSource] = []
    private(set) var localTrackCount = 0
    private(set) var isScanning = false
    private(set) var isFetchingArtwork = false
    private(set) var isAnalyzingAudio = false
    private(set) var lastScannedAt: Date?
    var errorMessage: String?

    var autoFetchArtwork: Bool {
        didSet {
            guard oldValue != autoFetchArtwork else { return }
            metadataDefaults.set(autoFetchArtwork, forKey: Self.autoFetchArtworkKey)
            if autoFetchArtwork {
                triggerArtworkEnrichment()
            } else {
                artworkTask?.cancel()
                artworkTask = nil
                isFetchingArtwork = false
            }
        }
    }

    @ObservationIgnored private let store: IOSLibrarySyncStore?
    @ObservationIgnored private let registry: LocalSourceAccessRegistry
    @ObservationIgnored private let metadataDefaults: UserDefaults
    @ObservationIgnored private let artworkFetcher: ArtworkFetcher
    @ObservationIgnored private let audioAnalyzer: AudioAnalyzer
    @ObservationIgnored private let onLibraryChanged: @MainActor () -> Void
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var artworkTask: Task<Void, Never>?
    @ObservationIgnored private var analysisTask: Task<Void, Never>?

    private static let metadataVersionKey = "localLibrary.metadataVersion"
    private static let autoFetchArtworkKey = "localLibrary.autoFetchArtwork"

    static func isLocalTrack(_ trackID: String) -> Bool {
        trackID.hasPrefix(IOSLibrarySyncStore.localTrackPrefix)
    }

    init(
        store: IOSLibrarySyncStore?,
        registry: LocalSourceAccessRegistry = .shared,
        metadataDefaults: UserDefaults = .standard,
        artworkFetcher: @escaping ArtworkFetcher = { title, artists in
            await LocalArtworkLookup.fetchArtworkData(title: title, artists: artists)
        },
        audioAnalyzer: @escaping AudioAnalyzer = { url in
            await LocalLibraryManager.analyzeAudioFile(url: url)
        },
        onLibraryChanged: @escaping @MainActor () -> Void
    ) {
        self.store = store
        self.registry = registry
        self.metadataDefaults = metadataDefaults
        self.artworkFetcher = artworkFetcher
        self.audioAnalyzer = audioAnalyzer
        self.onLibraryChanged = onLibraryChanged
        self.autoFetchArtwork = metadataDefaults.object(forKey: Self.autoFetchArtworkKey) == nil
            ? true
            : metadataDefaults.bool(forKey: Self.autoFetchArtworkKey)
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

    func rescan(forceReindex: Bool = false) {
        guard let store else { return }
        scanTask?.cancel()
        isScanning = true
        errorMessage = nil
        let needsVersionUpgrade = metadataDefaults.integer(forKey: Self.metadataVersionKey) < LocalAudioMetadata.metadataVersion
        let effectiveForce = forceReindex || needsVersionUpgrade
        scanTask = Task {
            do {
                let result = try await Self.performScan(store: store, registry: registry, forceReindex: effectiveForce)
                guard !Task.isCancelled else { return }
                metadataDefaults.set(LocalAudioMetadata.metadataVersion, forKey: Self.metadataVersionKey)
                lastScannedAt = Date()
                refreshSourcesState()
                if result.addedOrUpdated > 0 || result.removed > 0 {
                    onLibraryChanged()
                }
                if autoFetchArtwork {
                    triggerArtworkEnrichment()
                }
                triggerAudioAnalysis()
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
    func rescanAndWait(forceReindex: Bool = false) async -> LocalScanResult? {
        guard let store else { return nil }
        scanTask?.cancel()
        isScanning = true
        errorMessage = nil
        defer { isScanning = false }
        let needsVersionUpgrade = metadataDefaults.integer(forKey: Self.metadataVersionKey) < LocalAudioMetadata.metadataVersion
        let effectiveForce = forceReindex || needsVersionUpgrade
        do {
            let result = try await Self.performScan(store: store, registry: registry, forceReindex: effectiveForce)
            metadataDefaults.set(LocalAudioMetadata.metadataVersion, forKey: Self.metadataVersionKey)
            lastScannedAt = Date()
            refreshSourcesState()
            if result.addedOrUpdated > 0 || result.removed > 0 {
                onLibraryChanged()
            }
            if autoFetchArtwork {
                triggerArtworkEnrichment()
            }
            triggerAudioAnalysis()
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
    func deleteTracks(trackIDs: [String]) async -> Int {
        guard let store else { return 0 }
        let uniqueLocalIDs = Array(Set(trackIDs.filter(Self.isLocalTrack)))
        guard !uniqueLocalIDs.isEmpty else { return 0 }

        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        artworkTask?.cancel()
        artworkTask = nil
        isFetchingArtwork = false
        analysisTask?.cancel()
        analysisTask = nil
        isAnalyzingAudio = false
        errorMessage = nil

        do {
            let locations = try store.localTrackLocations(for: uniqueLocalIDs)
            let locationByID = Dictionary(locations.map { ($0.trackID, $0) }, uniquingKeysWith: { first, _ in first })
            var removableIDs: [String] = []
            var firstError: Error?

            for trackID in uniqueLocalIDs {
                guard let location = locationByID[trackID],
                      let fileURL = registry.resolveURL(sourceID: location.sourceID, relativePath: location.relativePath) else {
                    removableIDs.append(trackID)
                    continue
                }
                let accessed = fileURL.startAccessingSecurityScopedResource()
                defer {
                    if accessed { fileURL.stopAccessingSecurityScopedResource() }
                }
                if FileManager.default.fileExists(atPath: fileURL.path) {
                    do {
                        try FileManager.default.removeItem(at: fileURL)
                        removableIDs.append(trackID)
                    } catch {
                        if firstError == nil { firstError = error }
                        Log.localLibrary.error("Unable to delete local track \(fileURL.lastPathComponent, privacy: .public): \(String(describing: error))")
                    }
                } else {
                    removableIDs.append(trackID)
                }
            }

            let removedCount = removableIDs.isEmpty ? 0 : try store.deleteLocalTracks(trackIDs: removableIDs)
            refreshSourcesState()
            if removedCount > 0 {
                onLibraryChanged()
            }
            if let firstError, removedCount == 0 {
                errorMessage = firstError.localizedDescription
            }
            return removedCount
        } catch {
            errorMessage = error.localizedDescription
            Log.localLibrary.error("Unable to delete local tracks: \(String(describing: error))")
            return 0
        }
    }

    func triggerArtworkEnrichment() {
        guard store != nil else { return }
        artworkTask?.cancel()
        artworkTask = Task { [weak self] in
            await self?.enrichMissingArtworkNow()
        }
    }

    @discardableResult
    func enrichMissingArtworkNow() async -> Int {
        guard let store else { return 0 }
        isFetchingArtwork = true
        defer { isFetchingArtwork = false }
        var updatedTotal = 0
        let fetcher = self.artworkFetcher

        do {
            while !Task.isCancelled {
                let batch = try store.tracksNeedingArtworkLookup(limit: 40)
                if batch.isEmpty { break }

                var results: [(trackID: String, lookupQuery: String, data: Data?)] = []
                await withTaskGroup(of: (String, String, Data?).self) { group in
                    var index = 0
                    let initialCount = min(3, batch.count)
                    while index < initialCount {
                        let item = batch[index]
                        index += 1
                        group.addTask {
                            let data = await fetcher(item.title, item.artists)
                            return (item.trackID, item.lookupQuery, data)
                        }
                    }
                    for await resolved in group {
                        results.append(resolved)
                        if index < batch.count, !Task.isCancelled {
                            let item = batch[index]
                            index += 1
                            group.addTask {
                                let data = await fetcher(item.title, item.artists)
                                return (item.trackID, item.lookupQuery, data)
                            }
                        }
                    }
                }

                guard !Task.isCancelled else { break }
                var batchUpdates = 0
                for item in results {
                    if let data = item.data, !data.isEmpty {
                        if try store.saveLocalTrackArtwork(trackID: item.trackID, data: data, source: "fetched", lookupQuery: item.lookupQuery) {
                            batchUpdates += 1
                        }
                    } else {
                        _ = try store.saveLocalTrackArtwork(trackID: item.trackID, data: nil, source: "missed", lookupQuery: item.lookupQuery)
                    }
                }
                if batchUpdates > 0 {
                    updatedTotal += batchUpdates
                    onLibraryChanged()
                }
                if batch.count < 40 { break }
            }
        } catch is CancellationError {
            return updatedTotal
        } catch {
            Log.localLibrary.error("Unable to enrich local artwork: \(String(describing: error))")
        }
        return updatedTotal
    }

    @discardableResult
    func setCustomArtwork(trackID: String, rawImageData: Data) async -> Bool {
        guard Self.isLocalTrack(trackID), let store else { return false }
        guard let normalized = LocalArtworkLookup.normalizedImageData(from: rawImageData) else {
            errorMessage = String(localized: "artwork_invalid_image")
            return false
        }
        do {
            let updated = try store.saveLocalTrackArtwork(trackID: trackID, data: normalized, source: "custom", lookupQuery: nil)
            if updated { onLibraryChanged() }
            return updated
        } catch {
            errorMessage = error.localizedDescription
            Log.localLibrary.error("Unable to save custom artwork: \(String(describing: error))")
            return false
        }
    }

    @discardableResult
    func fetchArtworkNow(trackID: String) async -> Bool {
        guard Self.isLocalTrack(trackID), let store else { return false }
        do {
            guard let info = try store.localTrackTitleAndArtists(for: trackID) else { return false }
            let lookupKey = LocalArtworkLookup.lookupKey(title: info.title, artists: info.artists)
            let data = await artworkFetcher(info.title, info.artists)
            if let data, !data.isEmpty {
                let updated = try store.saveLocalTrackArtwork(trackID: trackID, data: data, source: "fetched", lookupQuery: lookupKey)
                if updated { onLibraryChanged() }
                return updated
            } else {
                _ = try store.saveLocalTrackArtwork(trackID: trackID, data: nil, source: "missed", lookupQuery: lookupKey)
                return false
            }
        } catch {
            errorMessage = error.localizedDescription
            Log.localLibrary.error("Unable to fetch artwork for track \(trackID, privacy: .public): \(String(describing: error))")
            return false
        }
    }

    @discardableResult
    func clearArtwork(trackID: String) async -> Bool {
        guard Self.isLocalTrack(trackID), let store else { return false }
        do {
            let lookupKey = try store.localTrackTitleAndArtists(for: trackID)
                .map { LocalArtworkLookup.lookupKey(title: $0.title, artists: $0.artists) }
            let updated = try store.saveLocalTrackArtwork(trackID: trackID, data: nil, source: "cleared", lookupQuery: lookupKey)
            if updated { onLibraryChanged() }
            return updated
        } catch {
            errorMessage = error.localizedDescription
            Log.localLibrary.error("Unable to clear artwork for track \(trackID, privacy: .public): \(String(describing: error))")
            return false
        }
    }

    func triggerAudioAnalysis() {
        guard store != nil else { return }
        analysisTask?.cancel()
        analysisTask = Task(priority: .utility) { [weak self] in
            await self?.analyzePendingLocalTracksNow()
        }
    }

    @discardableResult
    func analyzePendingLocalTracksNow() async -> Int {
        guard let store else { return 0 }
        isAnalyzingAudio = true
        defer { isAnalyzingAudio = false }
        var analyzedTotal = 0
        var attemptedTrackIDs: Set<String> = []
        let analyzer = self.audioAnalyzer

        do {
            while !Task.isCancelled {
                let pending = try store.localTracksPendingAnalysis(
                    version: LocalAudioAnalyzer.analysisVersion,
                    limit: 20
                ).filter { !attemptedTrackIDs.contains($0.trackID) }
                guard !pending.isEmpty else { break }

                var resolvedItems: [(trackID: String, url: URL)] = []
                for item in pending {
                    attemptedTrackIDs.insert(item.trackID)
                    if let url = registry.resolveURL(sourceID: item.sourceID, relativePath: item.relativePath) {
                        resolvedItems.append((item.trackID, url))
                    }
                }
                guard !resolvedItems.isEmpty else { continue }

                var results: [(trackID: String, result: LocalAudioAnalyzer.RawResult)] = []
                await withTaskGroup(of: (String, LocalAudioAnalyzer.RawResult?).self) { group in
                    var index = 0
                    let initial = min(2, resolvedItems.count)
                    while index < initial {
                        let target = resolvedItems[index]
                        index += 1
                        group.addTask {
                            let result = await analyzer(target.url)
                            return (target.trackID, result)
                        }
                    }
                    for await (trackID, result) in group {
                        if let result {
                            results.append((trackID, result))
                        }
                        if index < resolvedItems.count, !Task.isCancelled {
                            let target = resolvedItems[index]
                            index += 1
                            group.addTask {
                                let result = await analyzer(target.url)
                                return (target.trackID, result)
                            }
                        }
                    }
                }

                guard !Task.isCancelled else { break }
                if !results.isEmpty {
                    let saved = try store.saveLocalAnalysisBatch(results, version: LocalAudioAnalyzer.analysisVersion)
                    if saved > 0 {
                        analyzedTotal += saved
                        onLibraryChanged()
                    }
                }
            }
        } catch is CancellationError {
            return analyzedTotal
        } catch {
            Log.localLibrary.error("Unable to analyze local tracks: \(String(describing: error))")
        }
        return analyzedTotal
    }

    @concurrent
    private static func analyzeAudioFile(url: URL) async -> LocalAudioAnalyzer.RawResult? {
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed { url.stopAccessingSecurityScopedResource() }
        }
        return LocalAudioAnalyzer.analyze(url: url)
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
            if let existing = registry.containment(for: url),
               !(existing.sourceID == IOSLibrarySyncStore.documentsSourceID && existing.relativePath.hasPrefix("Inbox/")) {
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
    private static func performScan(
        store: IOSLibrarySyncStore,
        registry: LocalSourceAccessRegistry,
        forceReindex: Bool
    ) async throws -> LocalScanResult {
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

                if !forceReindex,
                   let cached = existing[relativePath],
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
