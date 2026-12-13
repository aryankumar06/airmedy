import Foundation

struct LocalFolderSource: Identifiable, Equatable, Sendable {
    let id: String
    let displayName: String
    let trackCount: Int
    let isBuiltIn: Bool
    let isAccessible: Bool
}

struct LocalTrackFingerprint: Equatable, Sendable {
    let trackID: String
    let fileSize: Int64
    let modifiedAtMs: Int64
    let artworkPath: String?
}

struct LocalScanResult: Sendable {
    let totalTracks: Int
    let addedOrUpdated: Int
    let removed: Int
}

extension IOSLibrarySyncStore {
    func loadLocalSources() throws -> [(sourceID: String, kind: String, displayName: String, bookmarkData: Data, addedAt: Int64)] {
        try database.query("SELECT sourceId, kind, displayName, bookmarkData, addedAt FROM local_sources ORDER BY addedAt, displayName COLLATE NOCASE")
            .compactMap { row in
                guard let id = row["sourceId"]?.string,
                      let kind = row["kind"]?.string,
                      let name = row["displayName"]?.string,
                      let base64 = row["bookmarkData"]?.string,
                      let data = Data(base64Encoded: base64) else { return nil }
                return (id, kind, name, data, row["addedAt"]?.int64 ?? 0)
            }
    }

    func saveLocalSource(sourceID: String, kind: String, displayName: String, bookmarkData: Data) throws {
        try database.execute("""
            INSERT OR REPLACE INTO local_sources(sourceId, kind, displayName, bookmarkData, addedAt)
            VALUES(?, ?, ?, ?, ?)
            """, .text(sourceID), .text(kind), .text(displayName),
            .text(bookmarkData.base64EncodedString()), .integer(Int64(Date().timeIntervalSince1970 * 1000)))
    }

    func updateLocalSourceBookmark(sourceID: String, bookmarkData: Data) throws {
        try database.execute("UPDATE local_sources SET bookmarkData = ? WHERE sourceId = ?",
                             .text(bookmarkData.base64EncodedString()), .text(sourceID))
    }

    func removeLocalSource(sourceID: String) throws {
        let orphanArtwork = try database.transaction { () -> [String] in
            let removedIDs = try database.query("SELECT trackId FROM local_tracks WHERE sourceId = ?", .text(sourceID))
                .compactMap { $0["trackId"]?.string }
            try database.execute("DELETE FROM local_lyrics WHERE trackId IN (SELECT trackId FROM local_tracks WHERE sourceId = ?)",
                                 .text(sourceID))
            try database.execute("DELETE FROM local_tracks WHERE sourceId = ?", .text(sourceID))
            try database.execute("DELETE FROM local_sources WHERE sourceId = ?", .text(sourceID))
            if !removedIDs.isEmpty {
                try database.execute("DELETE FROM provider_lyrics WHERE trackId NOT IN (SELECT trackId FROM active_library_tracks)")
            }
            return try unreferencedLocalArtworkPaths()
        }
        orphanArtwork.forEach(removeFile)
    }

    func localSourceTrackCounts() throws -> [String: Int] {
        var counts: [String: Int] = [:]
        for row in try database.query("SELECT sourceId, COUNT(*) AS count FROM local_tracks GROUP BY sourceId") {
            if let sourceID = row["sourceId"]?.string, let count = row["count"]?.int {
                counts[sourceID] = count
            }
        }
        return counts
    }

    func localTrackCount() throws -> Int {
        try database.query("SELECT COUNT(*) AS count FROM local_tracks").first?["count"]?.int ?? 0
    }

    func existingLocalFingerprints(for sourceID: String) throws -> [String: LocalTrackFingerprint] {
        var result: [String: LocalTrackFingerprint] = [:]
        for row in try database.query("""
            SELECT trackId, relativePath, fileSize, modifiedAtMs, artworkPath
            FROM local_tracks WHERE sourceId = ?
            """, .text(sourceID)) {
            guard let relativePath = row["relativePath"]?.string,
                  let trackID = row["trackId"]?.string else { continue }
            result[relativePath] = LocalTrackFingerprint(
                trackID: trackID,
                fileSize: row["fileSize"]?.int64 ?? -1,
                modifiedAtMs: row["modifiedAtMs"]?.int64 ?? -1,
                artworkPath: row["artworkPath"]?.string
            )
        }
        return result
    }

    func applyLocalScan(
        scannedSourceIDs: Set<String>,
        upserts: [LocalAudioMetadata.ExtractedTrack],
        retainedTrackIDs: Set<String>
    ) throws -> LocalScanResult {
        var writtenArtworkPaths: [String] = []
        do {
            for track in upserts {
                if let artworkKey = track.artworkKey, let data = track.artworkData {
                    let relative = "\(Self.localArtworkDirectory)/\(artworkKey)"
                    let destination = filesDirectory.appendingPathComponent(relative)
                    if !FileManager.default.fileExists(atPath: destination.path) {
                        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try data.write(to: destination, options: .atomic)
                        var excluded = destination
                        var values = URLResourceValues()
                        values.isExcludedFromBackup = true
                        try? excluded.setResourceValues(values)
                        writtenArtworkPaths.append(relative)
                    }
                }
            }

            let (removedCount, orphanArtwork) = try database.transaction { () -> (Int, [String]) in
                for (index, track) in upserts.enumerated() {
                    let artworkPath = track.artworkKey.map { "\(Self.localArtworkDirectory)/\($0)" }
                    try database.execute("""
                        INSERT INTO local_tracks(trackId, sourceId, relativePath, fileSize, modifiedAtMs,
                            title, artists, album, albumId, artworkKey, artworkPath, playCount, createdAt,
                            discNumber, trackNumber, syncOrder, rawJson)
                        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?)
                        ON CONFLICT(trackId) DO UPDATE SET
                            sourceId = excluded.sourceId,
                            relativePath = excluded.relativePath,
                            fileSize = excluded.fileSize,
                            modifiedAtMs = excluded.modifiedAtMs,
                            title = excluded.title,
                            artists = excluded.artists,
                            album = excluded.album,
                            albumId = excluded.albumId,
                            artworkKey = excluded.artworkKey,
                            artworkPath = excluded.artworkPath,
                            discNumber = excluded.discNumber,
                            trackNumber = excluded.trackNumber,
                            rawJson = excluded.rawJson
                        """,
                        .text(track.trackID), .text(track.sourceID), .text(track.relativePath),
                        .integer(track.fileSize), .integer(track.modifiedAtMs),
                        .text(track.title), .text(track.artists), .text(track.album), .text(track.albumID),
                        SQLiteValue(track.artworkKey), SQLiteValue(artworkPath),
                        .text(track.createdAt), SQLiteValue(track.discNumber), SQLiteValue(track.trackNumber),
                        SQLiteValue(index), .text(track.rawJSON))

                    if let lyric = track.lyric {
                        try database.execute("""
                            INSERT OR REPLACE INTO local_lyrics(trackId, content, source, format)
                            VALUES(?, ?, ?, ?)
                            """, .text(track.trackID), .text(lyric.content), .text(lyric.source), SQLiteValue(lyric.format))
                    } else {
                        try database.execute("DELETE FROM local_lyrics WHERE trackId = ?", .text(track.trackID))
                    }
                }

                var removed = 0
                for sourceID in scannedSourceIDs {
                    let existing = try database.query("SELECT trackId FROM local_tracks WHERE sourceId = ?", .text(sourceID))
                        .compactMap { $0["trackId"]?.string }
                    let toDelete = existing.filter { !retainedTrackIDs.contains($0) }
                    for trackID in toDelete {
                        try database.execute("DELETE FROM local_lyrics WHERE trackId = ?", .text(trackID))
                        try database.execute("DELETE FROM local_tracks WHERE trackId = ?", .text(trackID))
                        removed += 1
                    }
                }

                if removed > 0 {
                    try database.execute("DELETE FROM provider_lyrics WHERE trackId NOT IN (SELECT trackId FROM active_library_tracks)")
                }

                let orphans = try unreferencedLocalArtworkPaths()
                return (removed, orphans)
            }

            orphanArtwork.forEach(removeFile)
            let total = try localTrackCount()
            return LocalScanResult(totalTracks: total, addedOrUpdated: upserts.count, removed: removedCount)
        } catch {
            writtenArtworkPaths.forEach(removeFile)
            throw error
        }
    }

    private func unreferencedLocalArtworkPaths() throws -> [String] {
        let artworkDir = filesDirectory.appendingPathComponent(Self.localArtworkDirectory)
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: artworkDir.path) else { return [] }
        let referenced = Set(
            try database.query("SELECT DISTINCT artworkPath FROM local_tracks WHERE artworkPath IS NOT NULL")
                .compactMap { $0["artworkPath"]?.string }
        )
        return files.map { "\(Self.localArtworkDirectory)/\($0)" }.filter { !referenced.contains($0) }
    }
}
