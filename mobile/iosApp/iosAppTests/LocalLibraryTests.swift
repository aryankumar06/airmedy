import AVFoundation
import SharedLogic
import UIKit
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
        let manager = LocalLibraryManager(
            store: store,
            registry: registry,
            artworkFetcher: { _, _ in nil },
            audioAnalyzer: { _ in nil }
        ) {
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

        let manager = LocalLibraryManager(
            store: store,
            registry: registry,
            artworkFetcher: { _, _ in nil },
            audioAnalyzer: { _ in nil }
        ) {}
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

    func testCleansMessyFilenamesAndPreservesTaggedMetadata() {
        let featTrack = LocalAudioMetadata.resolveTitleAndArtist(
            tagTitle: nil,
            tagArtist: nil,
            filename: "Fell For You - Shubh Ft. Sonam Bajwa (Official Video) | Latest Punjabi Song 2024"
        )
        XCTAssertEqual(featTrack.title, "Fell For You")
        XCTAssertEqual(featTrack.artist, "Shubh Ft. Sonam Bajwa")

        let underscoreTrack = LocalAudioMetadata.resolveTitleAndArtist(
            tagTitle: nil,
            tagArtist: nil,
            filename: "GTA_VI_-_Flower_In_A_Hurry"
        )
        XCTAssertEqual(underscoreTrack.title, "Flower In A Hurry")
        XCTAssertEqual(underscoreTrack.artist, "GTA VI")

        let socialHandleOnly = LocalAudioMetadata.resolveTitleAndArtist(
            tagTitle: nil,
            tagArtist: nil,
            filename: "PinDown.io_@vinodathlete_1773948123456"
        )
        XCTAssertEqual(socialHandleOnly.title, "vinodathlete")
        XCTAssertNil(socialHandleOnly.artist)

        let socialWithTitle = LocalAudioMetadata.resolveTitleAndArtist(
            tagTitle: nil,
            tagArtist: nil,
            filename: "PinDown.io_@vinodathlete_1773948123456_Night_Drive"
        )
        XCTAssertEqual(socialWithTitle.title, "Night Drive")
        XCTAssertEqual(socialWithTitle.artist, "vinodathlete")

        let mvTrack = LocalAudioMetadata.resolveTitleAndArtist(
            tagTitle: nil,
            tagArtist: nil,
            filename: "【MV】 『SHADOWBORN』 Hiroyuki Sawano"
        )
        XCTAssertEqual(mvTrack.title, "SHADOWBORN")
        XCTAssertEqual(mvTrack.artist, "Hiroyuki Sawano")

        let tagged = LocalAudioMetadata.resolveTitleAndArtist(
            tagTitle: "Shine On You Crazy Diamond (Parts I-V)",
            tagArtist: "Pink Floyd",
            filename: "ignored_filename"
        )
        XCTAssertEqual(tagged.title, "Shine On You Crazy Diamond (Parts I-V)")
        XCTAssertEqual(tagged.artist, "Pink Floyd")
    }

    @MainActor
    func testDeleteTracksRemovesFilesDatabaseRowsAndIgnoresSyncedIDs() async throws {
        let firstURL = docsDir.appendingPathComponent("Alpha - Song One.wav")
        let secondURL = docsDir.appendingPathComponent("Beta - Song Two.wav")
        try writeSilentAudio(at: firstURL, seconds: 1.0)
        try writeSilentAudio(at: secondURL, seconds: 1.0)

        try store.database.execute("INSERT INTO sync_plans VALUES('p1', 'desk', '{}', 'active', 1)")
        try store.database.execute("""
            INSERT INTO sync_tracks VALUES('p1', 'remote1', 'Remote', 'Artist', 'Album', 'al1', NULL, 0, '2025-01-01', 1, 1, 0, '{}')
            """)

        var revisionBumps = 0
        let defaultsSuiteName = "LocalLibraryTests.\(UUID().uuidString)"
        let defaultsSuite = UserDefaults(suiteName: defaultsSuiteName)!
        defer { defaultsSuite.removePersistentDomain(forName: defaultsSuiteName) }
        let manager = LocalLibraryManager(
            store: store,
            registry: registry,
            metadataDefaults: defaultsSuite,
            artworkFetcher: { _, _ in nil },
            audioAnalyzer: { _ in nil }
        ) {
            revisionBumps += 1
        }
        _ = await manager.rescanAndWait()

        let localTracks = try await store.libraryTracks().filter { LocalLibraryManager.isLocalTrack($0.id) }
        XCTAssertEqual(localTracks.count, 2)
        let firstID = try XCTUnwrap(localTracks.first?.id)
        let secondID = try XCTUnwrap(localTracks.last?.id)

        try await store.updateTrackMembership([firstID], playlistID: LibraryPlaylist.favoritesID, isMember: true)
        let revisionsBeforeDelete = revisionBumps

        let removed = await manager.deleteTracks(trackIDs: [firstID, secondID, "remote1"])
        XCTAssertEqual(removed, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondURL.path))
        XCTAssertEqual(manager.localTrackCount, 0)
        XCTAssertEqual(revisionBumps, revisionsBeforeDelete + 1)

        let remaining = try await store.libraryTracks()
        XCTAssertEqual(remaining.map(\.id), ["remote1"])
        let favorites = try await store.favoriteTrackIDs()
        XCTAssertTrue(favorites.isEmpty)
    }

    @MainActor
    func testArtworkLookupConfidenceAndCustomArtworkPersistence() async throws {
        let matched = LocalArtworkLookup.bestMatchArtworkURL(
            from: [
                .init(trackName: "Unrelated Track", artistName: "Someone Else",
                      artworkUrl100: "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg"),
                .init(trackName: "Fell For You", artistName: "Shubh",
                      artworkUrl100: "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg")
            ],
            title: "Fell For You",
            artists: "Shubh Ft. Sonam Bajwa"
        )
        XCTAssertEqual(matched?.absoluteString, "https://is1-ssl.mzstatic.com/image/thumb/600x600bb.jpg")

        let rejected = LocalArtworkLookup.bestMatchArtworkURL(
            from: [
                .init(trackName: "vinodathlete remix", artistName: "Random DJ",
                      artworkUrl100: "https://is1-ssl.mzstatic.com/image/thumb/100x100bb.jpg")
            ],
            title: "vinodathlete",
            artists: ""
        )
        XCTAssertNil(rejected)

        let songURL = docsDir.appendingPathComponent("Fell For You - Shubh Ft. Sonam Bajwa.wav")
        let clipURL = docsDir.appendingPathComponent("PinDown.io_@vinodathlete_1773948123456.wav")
        try writeSilentAudio(at: songURL, seconds: 1.0)
        try writeSilentAudio(at: clipURL, seconds: 1.0)

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24))
        let testImage = renderer.image { ctx in
            UIColor.systemPink.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        let fetchedBytes = try XCTUnwrap(testImage.jpegData(compressionQuality: 0.9))

        let defaultsSuiteName = "LocalArtworkTests.\(UUID().uuidString)"
        let defaultsSuite = UserDefaults(suiteName: defaultsSuiteName)!
        defer { defaultsSuite.removePersistentDomain(forName: defaultsSuiteName) }

        var lookupCalls = 0
        var revisions = 0
        let manager = LocalLibraryManager(
            store: store,
            registry: registry,
            metadataDefaults: defaultsSuite,
            artworkFetcher: { title, _ in
                lookupCalls += 1
                return title == "Fell For You" ? fetchedBytes : nil
            },
            audioAnalyzer: { _ in nil }
        ) {
            revisions += 1
        }
        manager.autoFetchArtwork = false

        _ = await manager.rescanAndWait()
        XCTAssertEqual(lookupCalls, 0)

        let enriched = await manager.enrichMissingArtworkNow()
        XCTAssertEqual(enriched, 1)
        XCTAssertEqual(lookupCalls, 2)

        // Running enrichment again skips both the resolved song and the missed clip.
        let secondEnrich = await manager.enrichMissingArtworkNow()
        XCTAssertEqual(secondEnrich, 0)
        XCTAssertEqual(lookupCalls, 2)

        let tracksAfterFetch = try await store.libraryTracks()
        let songTrack = try XCTUnwrap(tracksAfterFetch.first { $0.title == "Fell For You" })
        let clipTrack = try XCTUnwrap(tracksAfterFetch.first { $0.title == "vinodathlete" })
        XCTAssertNotNil(songTrack.artworkURL)
        XCTAssertNil(clipTrack.artworkURL)

        // Manual custom artwork is saved for the clip and survives forceReindex scans.
        let didSetCustom = await manager.setCustomArtwork(trackID: clipTrack.id, rawImageData: fetchedBytes)
        XCTAssertTrue(didSetCustom)
        _ = await manager.rescanAndWait(forceReindex: true)
        let tracksAfterReindex = try await store.libraryTracks()
        let updatedClip = try XCTUnwrap(tracksAfterReindex.first { $0.id == clipTrack.id })
        XCTAssertNotNil(updatedClip.artworkURL)

        // Clearing custom artwork removes it cleanly.
        let cleared = await manager.clearArtwork(trackID: clipTrack.id)
        XCTAssertTrue(cleared)
        let finalTracks = try await store.libraryTracks()
        let clearedClip = try XCTUnwrap(finalTracks.first { $0.id == clipTrack.id })
        XCTAssertNil(clearedClip.artworkURL)
    }

    @MainActor
    func testOnDeviceAudioAnalyzerPopulatesMoodRadioAndRecommendations() async throws {
        let calmOne = docsDir.appendingPathComponent("Calm One.wav")
        let calmTwo = docsDir.appendingPathComponent("Calm Two.wav")
        let brightLoud = docsDir.appendingPathComponent("Bright Loud.wav")
        try writeToneAudio(at: calmOne, seconds: 1.5, frequency: 220, amplitude: 0.06, pulseHz: nil)
        try writeToneAudio(at: calmTwo, seconds: 1.5, frequency: 240, amplitude: 0.08, pulseHz: nil)
        try writeToneAudio(at: brightLoud, seconds: 1.5, frequency: 2_600, amplitude: 0.75, pulseHz: 2.0)

        let defaultsSuiteName = "LocalAnalysisTests.\(UUID().uuidString)"
        let defaultsSuite = UserDefaults(suiteName: defaultsSuiteName)!
        defer { defaultsSuite.removePersistentDomain(forName: defaultsSuiteName) }

        let manager = LocalLibraryManager(
            store: store,
            registry: registry,
            metadataDefaults: defaultsSuite,
            artworkFetcher: { _, _ in nil }
        ) {}
        manager.autoFetchArtwork = false

        _ = await manager.rescanAndWait()
        let analyzedCount = await manager.analyzePendingLocalTracksNow()
        XCTAssertEqual(analyzedCount, 3)

        let tracks = try await store.libraryTracks()
        let calmOneID = try XCTUnwrap(tracks.first { $0.title == "Calm One" }?.id)
        let calmTwoID = try XCTUnwrap(tracks.first { $0.title == "Calm Two" }?.id)
        let brightID = try XCTUnwrap(tracks.first { $0.title == "Bright Loud" }?.id)

        let moodTracks = try store.moodRadioTracks()
        XCTAssertEqual(Set(moodTracks.map(\.id)), Set([calmOneID, calmTwoID, brightID]))

        let calmMood = try XCTUnwrap(moodTracks.first { $0.id == calmOneID })
        let brightMood = try XCTUnwrap(moodTracks.first { $0.id == brightID })
        XCTAssertGreaterThan(brightMood.energy?.doubleValue ?? 0, calmMood.energy?.doubleValue ?? 1)
        XCTAssertGreaterThan(brightMood.brightness?.doubleValue ?? 0, calmMood.brightness?.doubleValue ?? 1)

        // Second pass finds no pending tracks left to analyze.
        let secondAnalyze = await manager.analyzePendingLocalTracksNow()
        XCTAssertEqual(secondAnalyze, 0)

        let recommended = try store.recommendedTrackIDs(seedID: calmOneID, excludedIDs: [], limit: 2)
        XCTAssertEqual(recommended.first, calmTwoID)
    }

    @MainActor
    func testHybridRecommendationsAndAutoPlayContinueQueue() async throws {
        let a1 = docsDir.appendingPathComponent("Shubh - Track One.wav")
        let a2 = docsDir.appendingPathComponent("Shubh Ft. Guest - Track Two.wav")
        let b1 = docsDir.appendingPathComponent("Other Artist - Track Three.wav")
        try writeSilentAudio(at: a1, seconds: 0.6)
        try writeSilentAudio(at: a2, seconds: 0.6)
        try writeSilentAudio(at: b1, seconds: 0.6)

        let defaultsSuiteName = "HybridRecsTests.\(UUID().uuidString)"
        let defaultsSuite = UserDefaults(suiteName: defaultsSuiteName)!
        defer { defaultsSuite.removePersistentDomain(forName: defaultsSuiteName) }

        let manager = LocalLibraryManager(
            store: store,
            registry: registry,
            metadataDefaults: defaultsSuite,
            artworkFetcher: { _, _ in nil },
            audioAnalyzer: { _ in nil }
        ) {}
        manager.autoFetchArtwork = false

        _ = await manager.rescanAndWait()
        let tracks = try await store.libraryTracks()
        let a1ID = try XCTUnwrap(tracks.first { $0.title == "Track One" }?.id)
        let a2ID = try XCTUnwrap(tracks.first { $0.title == "Track Two" }?.id)
        let b1ID = try XCTUnwrap(tracks.first { $0.title == "Track Three" }?.id)

        // Metadata affinity ranks the matching artist first even before audio analysis completes.
        let recs = try store.recommendedTrackIDs(seedID: a1ID, excludedIDs: [], limit: 5)
        XCTAssertEqual(recs.first, a2ID)
        XCTAssertEqual(Set(recs), Set([a2ID, b1ID]))

        let sessionSuite = "HybridAutoPlaySession.\(UUID().uuidString)"
        let sessionDefaults = try XCTUnwrap(UserDefaults(suiteName: sessionSuite))
        defer { sessionDefaults.removePersistentDomain(forName: sessionSuite) }
        let session = PlaybackSessionStore(defaults: sessionDefaults)
        session.save(.init(snapshot: PlaybackQueueSnapshot(
            originalTrackIds: [a1ID],
            activeTrackIds: [a1ID],
            currentIndex: 0,
            shuffle: false,
            repeatMode: .off
        ), positionMs: 0))

        let controls = NowPlayingControls(favoriteMembership: { _ in nil }, updateFavoriteMembership: { _, _ in })
        defer { controls.teardown() }
        let service = PlaybackService(library: store, sessionStore: session, controls: controls, deviceID: { nil })
        var settings = PlaybackSettings()
        settings.autoPlaySimilar = true
        await service.start(settings: settings, onNormalizationUnavailable: {})

        let nextTrackID = await service.next()
        XCTAssertEqual(nextTrackID, a2ID)
        var updates = await service.updates().makeAsyncIterator()
        let snapshot = await updates.next()
        XCTAssertEqual(snapshot?.moodRadioActive, true)
        XCTAssertEqual(snapshot?.queue.trackIDs.prefix(2).map(\.self), [a1ID, a2ID])
        await service.clearQueue()
    }

    private func writeToneAudio(
        at url: URL,
        seconds: Double,
        frequency: Double,
        amplitude: Double,
        pulseHz: Double?
    ) throws {
        let sampleRate = 44_100.0
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let frames = AVAudioFrameCount((seconds * sampleRate).rounded())
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channel = try XCTUnwrap(buffer.floatChannelData?[0])
        for index in 0..<Int(frames) {
            let t = Double(index) / sampleRate
            let envelope = pulseHz.map { 0.4 + 0.6 * max(0, sin(2 * .pi * $0 * t)) } ?? 1.0
            channel[index] = Float(amplitude * envelope * sin(2 * .pi * frequency * t))
        }
        try file.write(from: buffer)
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
