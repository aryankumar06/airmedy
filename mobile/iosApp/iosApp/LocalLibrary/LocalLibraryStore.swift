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
            try database.execute("DELETE FROM local_analysis WHERE trackId IN (SELECT trackId FROM local_tracks WHERE sourceId = ?)",
                                 .text(sourceID))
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
                if let artworkKey = track.artworkKey, let data = track.artworkData,
                   let written = try writeLocalArtworkFile(data, key: artworkKey) {
                    writtenArtworkPaths.append(written)
                }
            }

            let (removedCount, orphanArtwork) = try database.transaction { () -> (Int, [String]) in
                for (index, track) in upserts.enumerated() {
                    let artworkPath = track.artworkKey.map { "\(Self.localArtworkDirectory)/\($0)" }
                    let artworkSource = track.artworkKey != nil ? "embedded" : nil
                    try database.execute("""
                        INSERT INTO local_tracks(trackId, sourceId, relativePath, fileSize, modifiedAtMs,
                            title, artists, album, albumId, artworkKey, artworkPath, artworkSource, artworkLookupQuery,
                            playCount, createdAt, discNumber, trackNumber, syncOrder, rawJson)
                        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, 0, ?, ?, ?, ?, ?)
                        ON CONFLICT(trackId) DO UPDATE SET
                            sourceId = excluded.sourceId,
                            relativePath = excluded.relativePath,
                            fileSize = excluded.fileSize,
                            modifiedAtMs = excluded.modifiedAtMs,
                            title = excluded.title,
                            artists = excluded.artists,
                            album = excluded.album,
                            albumId = excluded.albumId,
                            artworkKey = CASE
                                WHEN local_tracks.artworkSource = 'custom' AND local_tracks.artworkPath IS NOT NULL THEN local_tracks.artworkKey
                                WHEN excluded.artworkKey IS NOT NULL THEN excluded.artworkKey
                                WHEN local_tracks.artworkSource = 'fetched' AND local_tracks.artworkPath IS NOT NULL THEN local_tracks.artworkKey
                                ELSE NULL
                            END,
                            artworkPath = CASE
                                WHEN local_tracks.artworkSource = 'custom' AND local_tracks.artworkPath IS NOT NULL THEN local_tracks.artworkPath
                                WHEN excluded.artworkPath IS NOT NULL THEN excluded.artworkPath
                                WHEN local_tracks.artworkSource = 'fetched' AND local_tracks.artworkPath IS NOT NULL THEN local_tracks.artworkPath
                                ELSE NULL
                            END,
                            artworkSource = CASE
                                WHEN local_tracks.artworkSource = 'custom' AND local_tracks.artworkPath IS NOT NULL THEN 'custom'
                                WHEN excluded.artworkKey IS NOT NULL THEN 'embedded'
                                WHEN local_tracks.artworkSource = 'fetched' AND local_tracks.artworkPath IS NOT NULL THEN 'fetched'
                                WHEN local_tracks.title = excluded.title AND local_tracks.artists = excluded.artists THEN local_tracks.artworkSource
                                ELSE NULL
                            END,
                            artworkLookupQuery = CASE
                                WHEN local_tracks.artworkSource IN ('custom', 'fetched') AND local_tracks.artworkPath IS NOT NULL THEN local_tracks.artworkLookupQuery
                                WHEN excluded.artworkKey IS NOT NULL THEN NULL
                                WHEN local_tracks.title = excluded.title AND local_tracks.artists = excluded.artists THEN local_tracks.artworkLookupQuery
                                ELSE NULL
                            END,
                            discNumber = excluded.discNumber,
                            trackNumber = excluded.trackNumber,
                            rawJson = excluded.rawJson
                        """,
                        .text(track.trackID), .text(track.sourceID), .text(track.relativePath),
                        .integer(track.fileSize), .integer(track.modifiedAtMs),
                        .text(track.title), .text(track.artists), .text(track.album), .text(track.albumID),
                        SQLiteValue(track.artworkKey), SQLiteValue(artworkPath), SQLiteValue(artworkSource),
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
                        try database.execute("DELETE FROM local_analysis WHERE trackId = ?", .text(trackID))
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

    func localTrackLocations(for trackIDs: [String]) throws -> [(trackID: String, sourceID: String, relativePath: String)] {
        guard !trackIDs.isEmpty else { return [] }
        let placeholders = Array(repeating: "?", count: trackIDs.count).joined(separator: ", ")
        let bindings = trackIDs.map { SQLiteValue.text($0) }
        return try database.query(
            "SELECT trackId, sourceId, relativePath FROM local_tracks WHERE trackId IN (\(placeholders))",
            arguments: bindings
        ).compactMap { row in
            guard let trackID = row["trackId"]?.string,
                  let sourceID = row["sourceId"]?.string,
                  let relativePath = row["relativePath"]?.string else { return nil }
            return (trackID, sourceID, relativePath)
        }
    }

    @discardableResult
    func deleteLocalTracks(trackIDs: [String]) throws -> Int {
        guard !trackIDs.isEmpty else { return 0 }
        let (removedCount, orphanArtwork) = try database.transaction { () -> (Int, [String]) in
            var removed = 0
            for trackID in trackIDs {
                try database.execute("DELETE FROM local_analysis WHERE trackId = ?", .text(trackID))
                try database.execute("DELETE FROM local_lyrics WHERE trackId = ?", .text(trackID))
                try database.execute("DELETE FROM playlist_edits WHERE trackId = ?", .text(trackID))
                let deleted = try database.query("DELETE FROM local_tracks WHERE trackId = ? RETURNING trackId", .text(trackID))
                removed += deleted.count
            }
            if removed > 0 {
                try database.execute("DELETE FROM provider_lyrics WHERE trackId NOT IN (SELECT trackId FROM active_library_tracks)")
            }
            return (removed, try unreferencedLocalArtworkPaths())
        }
        orphanArtwork.forEach(removeFile)
        return removedCount
    }

    func localTracksPendingAnalysis(version: Int, limit: Int = 20) throws -> [(trackID: String, sourceID: String, relativePath: String)] {
        try database.query("""
            SELECT lt.trackId, lt.sourceId, lt.relativePath
            FROM local_tracks lt
            LEFT JOIN local_analysis la ON la.trackId = lt.trackId
            WHERE la.trackId IS NULL OR la.analysisVersion < ?
            ORDER BY lt.syncOrder, lt.createdAt DESC
            LIMIT ?
            """, .integer(Int64(version)), .integer(Int64(max(1, limit)))).compactMap { row in
            guard let trackID = row["trackId"]?.string,
                  let sourceID = row["sourceId"]?.string,
                  let relativePath = row["relativePath"]?.string else { return nil }
            return (trackID, sourceID, relativePath)
        }
    }

    @discardableResult
    func saveLocalAnalysisBatch(
        _ entries: [(trackID: String, result: LocalAudioAnalyzer.RawResult)],
        version: Int
    ) throws -> Int {
        guard !entries.isEmpty else { return 0 }
        return try database.transaction {
            for entry in entries {
                let r = entry.result
                try database.execute("""
                    INSERT INTO local_analysis(trackId, rms, spectralCentroid, spectralFlux, crest,
                        onsetVariance, energy, danceability, brightness, tempo, loudnessLufs, truePeak, analysisVersion)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(trackId) DO UPDATE SET
                        rms = excluded.rms,
                        spectralCentroid = excluded.spectralCentroid,
                        spectralFlux = excluded.spectralFlux,
                        crest = excluded.crest,
                        onsetVariance = excluded.onsetVariance,
                        energy = excluded.energy,
                        danceability = excluded.danceability,
                        brightness = excluded.brightness,
                        tempo = excluded.tempo,
                        loudnessLufs = excluded.loudnessLufs,
                        truePeak = excluded.truePeak,
                        analysisVersion = excluded.analysisVersion
                    """,
                    .text(entry.trackID), .real(r.rms), .real(r.spectralCentroid), .real(r.spectralFlux),
                    .real(r.crest), .real(r.onsetVariance), .real(r.energy), .real(r.danceability),
                    .real(r.brightness), .real(r.tempo), SQLiteValue(r.loudnessLufs), SQLiteValue(r.truePeak),
                    .integer(Int64(version)))
            }

            let allRows = try database.query("""
                SELECT trackId, rms, spectralCentroid, spectralFlux, crest, onsetVariance,
                    energy, danceability, brightness, tempo, loudnessLufs, truePeak
                FROM local_analysis
                WHERE analysisVersion = ?
                """, .integer(Int64(version)))

            var parsed: [(trackID: String, features: LocalAudioAnalyzer.RawResult)] = []
            for row in allRows {
                guard let id = row["trackId"]?.string,
                      let rms = row["rms"]?.double,
                      let centroid = row["spectralCentroid"]?.double,
                      let flux = row["spectralFlux"]?.double,
                      let crest = row["crest"]?.double,
                      let onsetVariance = row["onsetVariance"]?.double,
                      let energy = row["energy"]?.double,
                      let danceability = row["danceability"]?.double,
                      let brightness = row["brightness"]?.double,
                      let tempo = row["tempo"]?.double else { continue }
                let raw = LocalAudioAnalyzer.RawResult(
                    rms: rms, spectralCentroid: centroid, spectralFlux: flux, crest: crest,
                    onsetVariance: onsetVariance, tempo: tempo, energy: energy,
                    danceability: danceability, brightness: brightness,
                    loudnessLufs: row["loudnessLufs"]?.double, truePeak: row["truePeak"]?.double
                )
                parsed.append((id, raw))
            }

            let recomputed = LocalAudioAnalyzer.recomputeMoodScores(for: parsed)
            for (trackID, scores) in recomputed {
                try database.execute("""
                    UPDATE local_analysis SET energy = ?, danceability = ?, brightness = ? WHERE trackId = ?
                    """, .real(scores.energy), .real(scores.danceability), .real(scores.brightness), .text(trackID))
            }
            return entries.count
        }
    }

    func localTrackTitleAndArtists(for trackID: String) throws -> (title: String, artists: String)? {
        guard let row = try database.query(
            "SELECT title, artists FROM local_tracks WHERE trackId = ?",
            .text(trackID)
        ).first, let title = row["title"]?.string else { return nil }
        return (title, row["artists"]?.string ?? "")
    }

    func tracksNeedingArtworkLookup(limit: Int = 50) throws -> [(trackID: String, title: String, artists: String, lookupQuery: String)] {
        let rows = try database.query("""
            SELECT trackId, title, artists, artworkLookupQuery
            FROM local_tracks
            WHERE artworkPath IS NULL
              AND COALESCE(artworkSource, '') != 'custom'
              AND title != ''
              AND title != 'Unknown song'
            ORDER BY syncOrder, createdAt DESC
            """)
        var pending: [(trackID: String, title: String, artists: String, lookupQuery: String)] = []
        for row in rows {
            guard let trackID = row["trackId"]?.string,
                  let title = row["title"]?.string else { continue }
            let artists = row["artists"]?.string ?? ""
            let lookupKey = LocalArtworkLookup.lookupKey(title: title, artists: artists)
            if row["artworkLookupQuery"]?.string == lookupKey { continue }
            pending.append((trackID, title, artists, lookupKey))
            if pending.count >= max(1, limit) { break }
        }
        return pending
    }

    @discardableResult
    func saveLocalTrackArtwork(trackID: String, data: Data?, source: String, lookupQuery: String?) throws -> Bool {
        var writtenPath: String?
        let artworkKey: String?
        let artworkPath: String?

        if let data, !data.isEmpty {
            artworkKey = data.sha256Hex
            let relative = "\(Self.localArtworkDirectory)/\(artworkKey!)"
            writtenPath = try writeLocalArtworkFile(data, key: artworkKey!)
            artworkPath = relative
        } else {
            artworkKey = nil
            artworkPath = nil
        }

        do {
            let (updated, orphanArtwork) = try database.transaction { () -> (Bool, [String]) in
                let changed: [SQLiteDatabase.Row]
                if artworkPath == nil, source == "missed" {
                    changed = try database.query("""
                        UPDATE local_tracks
                        SET artworkSource = 'missed', artworkLookupQuery = ?
                        WHERE trackId = ? AND artworkPath IS NULL
                        RETURNING trackId
                        """, SQLiteValue(lookupQuery), .text(trackID))
                } else {
                    changed = try database.query("""
                        UPDATE local_tracks
                        SET artworkKey = ?, artworkPath = ?, artworkSource = ?, artworkLookupQuery = ?
                        WHERE trackId = ?
                        RETURNING trackId
                        """, SQLiteValue(artworkKey), SQLiteValue(artworkPath), SQLiteValue(source),
                        SQLiteValue(lookupQuery), .text(trackID))
                }
                return (!changed.isEmpty, try unreferencedLocalArtworkPaths())
            }
            orphanArtwork.forEach(removeFile)
            return updated
        } catch {
            if let writtenPath { removeFile(writtenPath) }
            throw error
        }
    }

    private func writeLocalArtworkFile(_ data: Data, key: String) throws -> String? {
        let relative = "\(Self.localArtworkDirectory)/\(key)"
        let destination = filesDirectory.appendingPathComponent(relative)
        guard !FileManager.default.fileExists(atPath: destination.path) else { return nil }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
        var excluded = destination
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? excluded.setResourceValues(values)
        return relative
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
