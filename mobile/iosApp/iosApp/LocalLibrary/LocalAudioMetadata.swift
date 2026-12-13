import AVFoundation
import CryptoKit
import Foundation
import SFBAudioEngine
import UniformTypeIdentifiers

struct LocalAudioMetadata: Sendable {
    struct ExtractedTrack: Sendable {
        let trackID: String
        let sourceID: String
        let relativePath: String
        let fileSize: Int64
        let modifiedAtMs: Int64
        let title: String
        let artists: String
        let album: String
        let albumID: String
        let artworkKey: String?
        let artworkData: Data?
        let createdAt: String
        let discNumber: Int
        let trackNumber: Int
        let rawJSON: String
        let lyric: (content: String, source: String, format: String?)?
    }

    static let supportedExtensions: Set<String> = {
        let sfb = Set(AudioFile.supportedPathExtensions.map { $0.lowercased() })
        let extra: Set<String> = [
            "mp3", "m4a", "m4b", "aac", "flac", "wav", "wave",
            "aiff", "aif", "aifc", "ogg", "oga", "opus", "wv",
            "ape", "mpc", "spx", "tta", "dsf", "dff", "caf"
        ]
        return sfb.union(extra)
    }()

    static let pickerContentTypes: [UTType] = {
        var types: [UTType] = [.audio, .mp3, .wav, .aiff, .mpeg4Audio]
        for ext in ["flac", "ogg", "oga", "opus", "wv", "ape", "mpc", "dsf", "dff", "tta", "m4b", "caf", "aac"] {
            if let type = UTType(filenameExtension: ext), !types.contains(type) {
                types.append(type)
            }
        }
        return types
    }()

    static func isSupportedAudioFile(_ url: URL) -> Bool {
        guard !url.hasDirectoryPath else { return false }
        let ext = url.pathExtension.lowercased()
        guard !ext.isEmpty else { return false }
        return supportedExtensions.contains(ext) || AudioFile.handlesPaths(withExtension: ext)
    }

    static func stableTrackID(sourceID: String, relativePath: String) -> String {
        let key = "\(sourceID)\u{0}\(relativePath)"
        let digest = SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return "\(IOSLibrarySyncStore.localTrackPrefix)\(digest)"
    }

    static func extract(from url: URL, sourceID: String, relativePath: String,
                        fileSize: Int64, modifiedAtMs: Int64, createdAt: String) -> ExtractedTrack? {
        let trackID = stableTrackID(sourceID: sourceID, relativePath: relativePath)
        let ext = url.pathExtension.lowercased()

        let audioFile = try? AudioFile(readingPropertiesAndMetadataFrom: url)
        var durationSeconds = audioFile?.properties.duration ?? 0
        var sampleRate = audioFile?.properties.sampleRate.map { Int($0.rounded()) } ?? 0
        var bitDepth = audioFile?.properties.bitDepth ?? 0
        var bitrate = audioFile?.properties.bitrate.map { Int($0.rounded()) } ?? 0
        var formatName = audioFile?.properties.formatName ?? ""

        // Fall back to SFBAudioEngine's decoders when AudioFile cannot parse container tags (e.g. CAF or raw AAC).
        if audioFile == nil || durationSeconds <= 0 {
            let fallbackDecoder: (any PCMDecoding)? = (try? AudioDecoder(url: url, detectContentType: true))
                ?? (try? DSDPCMDecoder(decoder: DSDDecoder(url: url, detectContentType: true)))
            if let decoder = fallbackDecoder, (try? decoder.open()) != nil {
                defer { try? decoder.close() }
                let rate = decoder.processingFormat.sampleRate
                if durationSeconds <= 0, rate > 0, decoder.length > 0 {
                    durationSeconds = Double(decoder.length) / rate
                }
                if sampleRate <= 0, rate > 0 {
                    sampleRate = Int(rate.rounded())
                }
            } else if audioFile == nil {
                return nil
            }
        }

        let metadata = audioFile?.metadata
        let fallbackTitle = nonBlank(url.deletingPathExtension().lastPathComponent) ?? "Unknown song"
        let title = nonBlank(metadata?.title) ?? fallbackTitle
        let sortTitle = nonBlank(metadata?.titleSortOrder) ?? title

        let rawArtistNames = nonBlank(metadata?.artist) ?? ""
        let artistList = splitMultiValue(rawArtistNames, separators: [";"])
        let displayArtists = artistList.isEmpty ? "Unknown artist" : artistList.joined(separator: ", ")

        let rawAlbumArtistNames = nonBlank(metadata?.albumArtist) ?? ""
        let albumArtistList = splitMultiValue(rawAlbumArtistNames, separators: [";"])
        let artistSortOrder = nonBlank(metadata?.artistSortOrder)
        let albumArtistSortOrder = nonBlank(metadata?.albumArtistSortOrder)

        let albumTitle = nonBlank(metadata?.albumTitle) ?? ""
        let sortAlbumTitle = nonBlank(metadata?.albumTitleSortOrder) ?? albumTitle
        let albumOwner = albumArtistList.first ?? artistList.first ?? ""
        let albumID = albumTitle.isEmpty ? "" : stableEntityID(prefix: "local-album", parts: [albumOwner, albumTitle])

        let rawGenreNames = nonBlank(metadata?.genre) ?? ""
        let genreList = splitMultiValue(rawGenreNames, separators: [";", ","])

        let rawComposerNames = nonBlank(metadata?.composer) ?? ""
        let composerList = splitMultiValue(rawComposerNames, separators: [";"])
        let composerSortOrder = nonBlank(metadata?.composerSortOrder)

        let releaseDate = normalizeDate(metadata?.releaseDate)
        let trackNumber = max(0, metadata?.trackNumber ?? 0)
        let totalTracks = max(0, metadata?.trackTotal ?? 0)
        let discNumber = max(0, metadata?.discNumber ?? 0)
        let totalDiscs = max(0, metadata?.discTotal ?? 0)
        let bpm = max(0, metadata?.bpm ?? 0)
        let isrc = nonBlank(metadata?.isrc) ?? ""

        let artworkData = preferredArtworkData(from: metadata)
            ?? sidecarArtworkData(for: url)
        let artworkKey = artworkData.map { $0.sha256Hex }

        let normalizedFormat = normalizeFormat(extension: ext)
        let codec = deriveCodec(formatName: formatName, normalizedFormat: normalizedFormat)
        if bitrate <= 0, durationSeconds > 0, fileSize > 0 {
            bitrate = Int((Double(fileSize) * 8 / durationSeconds / 1_000).rounded())
        }

        let artistEntries = artistList.enumerated().map { index, name -> [String: Any] in
            var entry: [String: Any] = [
                "id": stableEntityID(prefix: "local-artist", parts: [name]),
                "name": name
            ]
            if index == 0, let artistSortOrder {
                entry["sort_name"] = artistSortOrder
            }
            if let artworkKey {
                entry["artwork_key"] = artworkKey
            }
            return entry
        }

        let albumArtistEntries = albumArtistList.enumerated().map { index, name -> [String: Any] in
            var entry: [String: Any] = [
                "id": stableEntityID(prefix: "local-artist", parts: [name]),
                "name": name
            ]
            if index == 0, let albumArtistSortOrder {
                entry["sort_name"] = albumArtistSortOrder
            }
            return entry
        }

        let genreEntries = genreList.map { name -> [String: Any] in
            var entry: [String: Any] = [
                "id": stableEntityID(prefix: "local-genre", parts: [name]),
                "name": name,
                "normalization_key": name.lowercased()
            ]
            if let artworkKey {
                entry["artwork_key"] = artworkKey
            }
            return entry
        }

        let composerEntries = composerList.enumerated().map { index, name -> [String: Any] in
            var entry: [String: Any] = [
                "id": stableEntityID(prefix: "local-composer", parts: [name]),
                "name": name,
                "normalization_key": (index == 0 ? composerSortOrder : nil) ?? name.lowercased()
            ]
            if let artworkKey {
                entry["artwork_key"] = artworkKey
            }
            return entry
        }

        var document: [String: Any] = [
            "id": trackID,
            "title": title,
            "sort_title": sortTitle,
            "artists": artistEntries,
            "raw_artist_names": rawArtistNames,
            "album_artists": albumArtistEntries,
            "raw_album_artist_names": rawAlbumArtistNames,
            "genres": genreEntries,
            "raw_genre_names": rawGenreNames,
            "composers": composerEntries,
            "raw_composer_names": rawComposerNames,
            "release_date": releaseDate,
            "original_date": releaseDate,
            "duration": Int(durationSeconds.rounded()),
            "track_number": trackNumber,
            "total_tracks": totalTracks,
            "disc_number": discNumber,
            "total_discs": totalDiscs,
            "bpm": bpm,
            "isrc": isrc,
            "format": normalizedFormat,
            "codec": codec,
            "sample_rate": sampleRate,
            "bit_depth": bitDepth,
            "bitrate": bitrate,
            "file_size": fileSize,
            "created_at": createdAt,
            "updated_at": createdAt,
            "is_local": true
        ]

        if !albumID.isEmpty {
            var albumObject: [String: Any] = [
                "id": albumID,
                "title": albumTitle,
                "sort_title": sortAlbumTitle,
                "release_date": releaseDate,
                "original_date": releaseDate,
                "created_at": createdAt
            ]
            if let artworkKey {
                albumObject["artwork_key"] = artworkKey
            }
            document["album"] = albumObject
        }

        if let artworkKey {
            document["artwork_key"] = artworkKey
        }

        let rawJSON = (try? JSONSerialization.data(withJSONObject: document))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "{}"

        let lyric = sidecarLyric(for: url) ?? embeddedLyric(from: metadata)

        return ExtractedTrack(
            trackID: trackID,
            sourceID: sourceID,
            relativePath: relativePath,
            fileSize: fileSize,
            modifiedAtMs: modifiedAtMs,
            title: title,
            artists: displayArtists,
            album: albumTitle,
            albumID: albumID,
            artworkKey: artworkKey,
            artworkData: artworkData,
            createdAt: createdAt,
            discNumber: discNumber,
            trackNumber: trackNumber,
            rawJSON: rawJSON,
            lyric: lyric
        )
    }

    private static func preferredArtworkData(from metadata: AudioMetadata?) -> Data? {
        guard let pictures = metadata?.attachedPictures, !pictures.isEmpty else { return nil }
        let preferred = pictures.first { $0.type == .frontCover } ?? pictures.first
        guard let data = preferred?.imageData, !data.isEmpty else { return nil }
        return data
    }

    private static func sidecarArtworkData(for audioURL: URL) -> Data? {
        let directory = audioURL.deletingLastPathComponent()
        let baseName = audioURL.deletingPathExtension().lastPathComponent
        let candidates = [baseName, "cover", "folder", "front", "artwork", "album"]
        let extensions = ["jpg", "jpeg", "png", "webp"]
        for name in candidates {
            for ext in extensions {
                for candidateExt in [ext, ext.uppercased()] {
                    let candidate = directory.appendingPathComponent(name).appendingPathExtension(candidateExt)
                    guard FileManager.default.fileExists(atPath: candidate.path),
                          let data = try? Data(contentsOf: candidate),
                          !data.isEmpty else { continue }
                    return data
                }
            }
        }
        return nil
    }

    private static func sidecarLyric(for audioURL: URL) -> (content: String, source: String, format: String?)? {
        let baseURL = audioURL.deletingPathExtension()
        for (ext, format) in [("lrc", "LRC"), ("ttml", "TTML"), ("txt", nil as String?)] {
            for candidateExt in [ext, ext.uppercased()] {
                let candidate = baseURL.appendingPathExtension(candidateExt)
                guard FileManager.default.fileExists(atPath: candidate.path),
                      let data = try? Data(contentsOf: candidate),
                      let text = String(data: data, encoding: .utf8),
                      let clean = nonBlank(text) else { continue }
                let resolvedFormat = format ?? (looksLikeLRC(clean) ? "LRC" : nil)
                return (clean, "sidecar", resolvedFormat)
            }
        }
        return nil
    }

    private static func embeddedLyric(from metadata: AudioMetadata?) -> (content: String, source: String, format: String?)? {
        guard let raw = metadata?.lyrics, let clean = nonBlank(raw) else { return nil }
        return (clean, "embedded", looksLikeLRC(clean) ? "LRC" : nil)
    }

    private static func looksLikeLRC(_ content: String) -> Bool {
        content.range(of: #"\[\d{1,2}:\d{2}(?:[.:]\d{1,3})?\]"#, options: .regularExpression) != nil
    }

    private static func splitMultiValue(_ value: String, separators: Set<Character>) -> [String] {
        guard !value.isEmpty else { return [] }
        let items = value.split(whereSeparator: { separators.contains($0) })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var seen: Set<String> = []
        return items.filter { seen.insert($0.lowercased()).inserted }
    }

    private static func stableEntityID(prefix: String, parts: [String]) -> String {
        let normalized = parts
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .joined(separator: "\u{0}")
        let digest = SHA256.hash(data: Data(normalized.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        return "\(prefix):\(digest)"
    }

    private static func normalizeDate(_ raw: String?) -> String {
        guard let text = nonBlank(raw) else { return "" }
        if text.count >= 10,
           text.prefix(10).range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
            return String(text.prefix(10))
        }
        if text.count >= 7,
           text.prefix(7).range(of: #"^\d{4}-\d{2}$"#, options: .regularExpression) != nil {
            return String(text.prefix(7))
        }
        if text.count >= 4,
           text.prefix(4).range(of: #"^\d{4}$"#, options: .regularExpression) != nil {
            return String(text.prefix(4))
        }
        return text
    }

    private static func normalizeFormat(extension ext: String) -> String {
        switch ext {
        case "aif", "aifc": "aiff"
        case "wave": "wav"
        case "oga": "ogg"
        case "m4b": "m4a"
        default: ext
        }
    }

    private static func deriveCodec(formatName: String, normalizedFormat: String) -> String {
        let lower = formatName.lowercased()
        if lower.contains("apple lossless") || lower.contains("alac") { return "ALAC" }
        if lower.contains("aac") { return "AAC" }
        if lower.contains("flac") { return "FLAC" }
        if lower.contains("mp3") || lower.contains("mpeg") { return "MP3" }
        if lower.contains("opus") { return "OPUS" }
        if lower.contains("vorbis") { return "VORBIS" }
        if lower.contains("wavpack") { return "WAVPACK" }
        if lower.contains("monkey") { return "APE" }
        if lower.contains("musepack") { return "MPC" }
        if lower.contains("speex") { return "SPEEX" }
        if lower.contains("true audio") { return "TTA" }
        if lower.contains("dsd") || lower.contains("dsf") { return "DSD" }
        if lower.contains("wave") || lower.contains("aiff") { return "PCM" }
        switch normalizedFormat {
        case "wav", "aiff", "caf": return "PCM"
        case "m4a", "mp4": return "AAC"
        default: return normalizedFormat.uppercased()
        }
    }

    private static func nonBlank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}
