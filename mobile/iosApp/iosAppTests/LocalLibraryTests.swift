import AVFoundation
import SharedLogic
import XCTest
@testable import Airmedy

final class LocalLibraryTests: XCTestCase {
    private var rootDir: URL!
    private var docsDir: URL!
    private var storeDir: URL!
    private var registry: LocalSourceAccessRegistry!
    private var store: IOSLibrarySyncStore!

    override func setUpWithError() throws {
        rootDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        docsDir = rootDir.appendingPathComponent("Documents", isDirectory: true)
        storeDir = rootDir.appendingPathComponent("Store", isDirectory: true)
        try FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        let capturedDocs = docsDir!
        registry = LocalSourceAccessRegistry(documentsProvider: { capturedDocs })
        store = try IOSLibrarySyncStore(filesDirectory: storeDir) { [registry] sourceID, relativePath in
            registry?.resolveURL(sourceID: sourceID, relativePath: relativePath)
        }
    }

    override func tearDownWithError() throws {
        registry.unregisterAll()
        store = nil
        try? FileManager.default.removeItem(at: rootDir)
    }

    @MainActor
    func testDiscoversLocalFilesPlaysFavoritesLyricsAndRevalidatesOnDelete() async throws {
        let albumDir = docsDir.appendingPathComponent("TestAlbum", isDirectory: true)
        try FileManager.default.createDirectory(at: albumDir, withIntermediateDirectories: true)
        let audioURL = albumDir.appendingPathComponent("Ocean Song.wav")
        try writeSilentAudio(at: audioURL, seconds: 1.5)
        let lrcURL = albumDir.appendingPathComponent("Ocean Song.lrc")
        try "[00:00.50]Hello waves\n".write(to: lrcURL, atomically: true, encoding: .utf8)
        let coverURL = albumDir.appendingPathComponent("cover.jpg")
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: coverURL)

        var libraryRevisions = 0
        let manager = LocalLibraryManager(store: store, registry: registry) {
            libraryRevisions += 1
        }
        let result = await manager.rescanAndWait()
        XCTAssertEqual(result?.totalTracks, 1)
        XCTAssertEqual(result?.addedOrUpdated, 1)
        XCTAssertEqual(libraryRevisions, 1)
        XCTAssertEqual(manager.localTrackCount, 1)

        // Incremental rescan with no changes skips re-indexing.
        let second = await manager.rescanAndWait()
        XCTAssertEqual(second?.addedOrUpdated, 0)
        XCTAssertEqual(second?.removed, 0)
        XCTAssertEqual(libraryRevisions, 1)

        // Track appears across Library, Home, Insight, Playback, and Lyrics without a desktop sync plan.
        let tracks = try await store.libraryTracks()
        XCTAssertEqual(tracks.count, 1)
        let track = try XCTUnwrap(tracks.first)
        XCTAssertEqual(track.title, "Ocean Song")
        XCTAssertTrue(track.id.hasPrefix(IOSLibrarySyncStore.localTrackPrefix))
        XCTAssertNotNil(track.artworkURL)

        let home = try await store.homeTracks()
        XCTAssertEqual(home.forgotten.map(\.id), [track.id])
        XCTAssertNotNil(home.forgotten.first?.artworkURL)

        let playbackItem = try XCTUnwrap(try store.playbackItem(trackID: track.id))
        XCTAssertEqual(playbackItem.audioURL.standardizedFileURL, audioURL.standardizedFileURL)
        XCTAssertNotNil(playbackItem.artworkURL)
        XCTAssertEqual(try store.availableTrackIDs([track.id]), [track.id])

        let insight = try await store.libraryInsight(.all, now: Date())
        XCTAssertEqual(insight.tracks, 1)

        let storedLyrics = try XCTUnwrap(try store.storedLyrics(trackID: track.id))
        XCTAssertEqual(storedLyrics.desktop?.source, "sidecar")
        XCTAssertEqual(storedLyrics.desktop?.format?.name, "LRC")

        // Favoriting and adding to a local playlist work without a paired desktop and stay local to reconciliation.
        try await store.updateTrackMembership([track.id], playlistID: LibraryPlaylist.favoritesID, isMember: true)
        let playlistID = try await store.createPlaylist(name: "On Device", artwork: nil)
        try await store.addTracksToPlaylist([track.id], playlistID: playlistID)
        let favorites = try await store.favoriteTrackIDs()
        XCTAssertEqual(favorites, [track.id])
        let playlists = try await store.libraryPlaylists()
        XCTAssertEqual(playlists.first { $0.id == playlistID }?.trackIDs, [track.id])

        let pendingMutations = try await store.pendingPlaylistMutations()
        XCTAssertFalse(pendingMutations.contains { $0.payload.trackId == track.id })

        // Recording a qualified play increments local playCount and keeps listening out of desktop sync snapshots.
        try store.recordListening(ListeningWriteQualifiedPlay(sourceDeviceId: "iphone", trackId: track.id, occurredAt: 1_700_000_000_000))
        let updatedTracks = try await store.libraryTracks()
        XCTAssertEqual(updatedTracks.first?.playCount, 1)
        let snapshot = try await store.listeningSnapshot(reconciliationId: "r1", sinceMs: 0)
        XCTAssertFalse(snapshot.dailyTracks.contains { $0.trackId == track.id })

        // Unpairing (clearSyncedMirror) preserves local tracks and local playlists.
        try store.database.execute("INSERT INTO sync_plans VALUES('p1', 'desk', '{}', 'active', 1)")
        try store.database.execute("""
            INSERT INTO sync_tracks VALUES('p1', 'remote1', 'Remote', 'Artist', 'Album', 'al1', NULL, 0, '2025-01-01', 1, 1, 0, '{}')
            """)
        try store.clearSyncedMirror()
        let remainingTracks = try await store.libraryTracks()
        XCTAssertEqual(remainingTracks.map(\.id), [track.id])
        let remainingPlaylists = try await store.libraryPlaylists()
        XCTAssertEqual(remainingPlaylists.first { $0.id == playlistID }?.trackIDs, [track.id])

        // Deleting the audio file removes the local track on rescan.
        try FileManager.default.removeItem(at: audioURL)
        let afterDelete = await manager.rescanAndWait()
        XCTAssertEqual(afterDelete?.removed, 1)
        let tracksAfterDelete = try await store.libraryTracks()
        XCTAssertTrue(tracksAfterDelete.isEmpty)
        XCTAssertNil(try store.playbackItem(trackID: track.id))
    }

    @MainActor
    func testImportFilesCopiesExternalAudioAndAvoidsDuplicateCopy() async throws {
        let externalDir = rootDir.appendingPathComponent("External", isDirectory: true)
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let externalFile = externalDir.appendingPathComponent("Track.wav")
        try writeSilentAudio(at: externalFile, seconds: 1.0)

        let manager = LocalLibraryManager(store: store, registry: registry) {}
        let firstIDs = await manager.importAudioFiles(urls: [externalFile])
        let secondIDs = await manager.importAudioFiles(urls: [externalFile])

        XCTAssertEqual(firstIDs.count, 1)
        XCTAssertEqual(firstIDs, secondIDs)
        let importedTracks = try await store.libraryTracks()
        XCTAssertEqual(importedTracks.count, 1)
    }

    func testMigratesFromVersionSevenToEight() throws {
        try store.database.execute("INSERT INTO sync_plans VALUES('p1', 'desk', '{}', 'active', 1)")
        try store.database.execute("""
            INSERT INTO sync_tracks VALUES('p1', 't1', 'Synced', 'Artist', 'Album', 'al1', NULL, 0, '2025-01-01', 1, 1, 0, '{}')
            """)
        try store.database.execute("DROP VIEW IF EXISTS active_library_tracks")
        try store.database.execute("DROP TABLE IF EXISTS local_lyrics")
        try store.database.execute("DROP TABLE IF EXISTS local_tracks")
        try store.database.execute("DROP TABLE IF EXISTS local_sources")
        try store.database.setUserVersion(7)
        store = nil

        store = try IOSLibrarySyncStore(filesDirectory: storeDir)
        XCTAssertEqual(store.database.userVersion, IOSLibrarySyncStore.schemaVersion)
        XCTAssertEqual(try store.activeTrackCount(), 1)
    }

    private func writeSilentAudio(at url: URL, seconds: Double) throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount((seconds * 44_100).rounded())
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        try file.write(from: buffer)
    }
}
