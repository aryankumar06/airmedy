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

    struct ParsedMetadata: Equatable, Sendable {
        let title: String
        let artist: String?
    }

    /// Increment whenever automatic title/artist cleanup rules change so existing local tracks re-index once.
    static let metadataVersion = 2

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
        let resolved = resolveTitleAndArtist(
            tagTitle: metadata?.title,
            tagArtist: metadata?.artist,
            filename: url.deletingPathExtension().lastPathComponent
        )
        let title = resolved.title
        let sortTitle = nonBlank(metadata?.titleSortOrder) ?? title

        let rawArtistNames = resolved.artist ?? ""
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

    /// Cleans downloader watermarks, video tags, and filename clutter into concise track title and artist names.
    static func resolveTitleAndArtist(
        tagTitle: String?,
        tagArtist: String?,
        filename: String
    ) -> ParsedMetadata {
        let cleanTagTitle = nonBlank(tagTitle)
        let cleanTagArtist = nonBlank(tagArtist).map {
            replacing(pattern: #"\s*-\s*Topic$"#, in: $0, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }.flatMap { $0.isEmpty ? nil : $0 }

        if let cleanTagTitle, let cleanTagArtist {
            let cleanedTitle = stripNoise(from: cleanTagTitle, preserveUnderscoresWhenSpaced: true)
            return ParsedMetadata(
                title: cleanedTitle.isEmpty ? cleanTagTitle : cleanedTitle,
                artist: cleanTagArtist
            )
        }

        let rawCandidate = cleanTagTitle ?? nonBlank(filename) ?? ""
        guard !rawCandidate.isEmpty else {
            return ParsedMetadata(title: "Unknown song", artist: cleanTagArtist)
        }

        var working = rawCandidate.replacingOccurrences(of: "｜", with: "|")
        working = stripHashtags(in: working)
        working = normalizeUnderscores(in: working)
        working = stripLeadingDownloaderPrefixes(in: working)
        working = stripNoiseBrackets(in: working)

        var handleArtistFallback: String?
        (working, handleArtistFallback) = extractSocialHandleAndLongIDs(in: working)

        working = stripLeadingTrackNumber(in: working)
        working = collapseWhitespace(working)

        let pipeSegments = splitCleanPipeSegments(working)
        var pipeArtistFallback: String?
        if let first = pipeSegments.first {
            working = first
            if pipeSegments.count == 2,
               !containsSpacedDash(first),
               !containsSpacedDash(pipeSegments[1]),
               !looksLikeNoiseOrLabel(pipeSegments[1]) {
                pipeArtistFallback = pipeSegments[1]
            }
        }

        working = stripTrailingNoiseSuffixes(in: working)
        working = trimSeparators(working)

        var parsedTitle = working
        var parsedArtist: String?

        if let cjk = extractCJKQuotedTitle(from: working) {
            parsedTitle = cjk.title
            parsedArtist = cjk.artist
        } else if let split = splitArtistAndTitle(from: working) {
            parsedTitle = split.title
            parsedArtist = split.artist
        }

        parsedTitle = trimSeparators(collapseWhitespace(parsedTitle))
        if let artist = parsedArtist {
            let cleanArtist = trimSeparators(collapseWhitespace(stripTrailingNoiseSuffixes(in: artist)))
            parsedArtist = cleanArtist.isEmpty ? nil : cleanArtist
        }

        if parsedTitle.isEmpty {
            parsedTitle = handleArtistFallback ?? trimSeparators(collapseWhitespace(normalizeUnderscores(in: rawCandidate)))
            if parsedTitle.isEmpty {
                parsedTitle = "Unknown song"
            }
        }

        let resolvedArtist = cleanTagArtist
            ?? parsedArtist
            ?? pipeArtistFallback
            ?? (parsedTitle.caseInsensitiveCompare(handleArtistFallback ?? "") == .orderedSame ? nil : handleArtistFallback)

        return ParsedMetadata(title: parsedTitle, artist: resolvedArtist)
    }

    private static func stripNoise(from value: String, preserveUnderscoresWhenSpaced: Bool) -> String {
        var result = stripHashtags(in: value)
        if !preserveUnderscoresWhenSpaced || !result.contains(" ") {
            result = normalizeUnderscores(in: result)
        }
        result = stripLeadingDownloaderPrefixes(in: result)
        result = stripNoiseBrackets(in: result)
        result = stripTrailingNoiseSuffixes(in: result)
        return trimSeparators(collapseWhitespace(result))
    }

    private static func normalizeUnderscores(in value: String) -> String {
        guard value.contains("_") else { return value }
        return collapseWhitespace(value.replacingOccurrences(of: "_", with: " "))
    }

    private static func stripHashtags(in value: String) -> String {
        replacing(pattern: #"(?:^|[\s_])#[A-Za-z][A-Za-z0-9_]{1,}"#, in: value, with: " ")
    }

    private static func stripLeadingDownloaderPrefixes(in value: String) -> String {
        var current = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"^(?:https?://)?(?:www\.)?[a-z0-9-]+\.(?:com|io|net|org|app|co|cc|me|is|tools|info|in|pk|nl|to|xyz|gg|fm)\b[\s\-|:\]\)]*"#,
            #"^(?:y2mate|yt1s|yt5s|ssstik|snaptik|pindown|savetik|spotdownloader|youtubetoolkit|yt2mp3)\b[\s\-|:\]\)]*"#
        ]
        for _ in 0..<2 {
            var changed = false
            for pattern in patterns {
                let updated = replacing(pattern: pattern, in: current, with: "", caseInsensitive: true)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if updated != current, !updated.isEmpty {
                    current = updated
                    changed = true
                }
            }
            if !changed { break }
        }
        return current
    }

    private static func stripNoiseBrackets(in value: String) -> String {
        var result = value
        let bracketPatterns = [
            #"\(([^()]{1,120})\)"#,
            #"\[([^\[\]]{1,120})\]"#,
            #"【([^【】]{1,120})】"#
        ]
        for pattern in bracketPatterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let nsString = result as NSString
            let matches = regex.matches(in: result, range: NSRange(location: 0, length: nsString.length))
            for match in matches.reversed() {
                guard match.numberOfRanges > 1 else { continue }
                let inner = nsString.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                let isTrailingCopyCounter = match.range.location + match.range.length == nsString.length
                    && inner.range(of: #"^\d$"#, options: .regularExpression) != nil
                if isTrailingCopyCounter || isNoiseTag(inner) {
                    let mutable = NSMutableString(string: result)
                    mutable.replaceCharacters(in: match.range, with: " ")
                    result = String(mutable)
                }
            }
        }
        return collapseWhitespace(result)
    }

    private static func isNoiseTag(_ text: String) -> Bool {
        let lower = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lower.isEmpty else { return true }
        if lower.range(of: #"^(?:https?://)?(?:www\.)?[a-z0-9-]+\.(?:com|io|net|org|app|co|cc|me|is|tools|info|in|pk|nl|to|xyz|gg|fm)$"#,
                       options: .regularExpression) != nil {
            return true
        }
        let noiseRegex = #"(?:official\s+(?:music\s+|lyric\s+|lyrics\s+)?(?:video|audio|mv|pv|visualizer|visualiser)|music\s+video|lyric\s+video|lyrics\s+video|\blyrics?\b|\bmv\b|\bpv\b|\bamv\b|\bvisuali[sz]er\b|audio\s+only|video\s+song|full\s+(?:song|video|audio|hd)|\bfull\s+hd\b|\buhd\b|\b4k\b|\b8k\b|\b1080p\b|\b720p\b|\b480p\b|\b\d{2,3}\s*kbps\b|\bhd\b|\bhq\b|ncs\s+release|free\s+download|\bmp3\b|\bm4a\b|\bflac\b|\baac\b|\bwav\b|\bopus\b|\bexplicit\b|\bclean\b|\bviral\b|\bshorts\b|youtubetoolkit|spotdownloader|y2mate|pindown)"#
        return lower.range(of: noiseRegex, options: .regularExpression) != nil
    }

    private static func extractSocialHandleAndLongIDs(in value: String) -> (cleaned: String, handleArtist: String?) {
        var working = value.trimmingCharacters(in: .whitespacesAndNewlines)
        var handleArtist: String?

        if let regex = try? NSRegularExpression(pattern: #"^@([A-Za-z0-9._-]+)(?:\s+|$)"#),
           let match = regex.firstMatch(in: working, range: NSRange(location: 0, length: (working as NSString).length)),
           match.numberOfRanges > 1 {
            let handle = (working as NSString).substring(with: match.range(at: 1))
                .trimmingCharacters(in: CharacterSet(charactersIn: "._- "))
            if !handle.isEmpty {
                handleArtist = handle
            }
            let remainder = (working as NSString).replacingCharacters(in: match.range, with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            working = remainder
        }

        let withoutIDs = collapseWhitespace(replacing(pattern: #"\b\d{6,}\b"#, in: working, with: " "))
        let trimmedWithoutIDs = trimSeparators(withoutIDs)
        if !trimmedWithoutIDs.isEmpty || handleArtist != nil {
            working = trimmedWithoutIDs
        }
        return (working, handleArtist)
    }

    private static func stripLeadingTrackNumber(in value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let punctuated = replacing(pattern: #"^\d{1,2}(?:\s*-\s*\d{1,2})?\s*[-.)]\s+"#, in: trimmed, with: "")
        if punctuated != trimmed, !punctuated.isEmpty {
            return punctuated
        }
        let spaced = replacing(pattern: #"^\d{2}\s+(?=\p{L})"#, in: trimmed, with: "")
        return spaced.isEmpty ? trimmed : spaced
    }

    private static func splitCleanPipeSegments(_ value: String) -> [String] {
        let parts = value.split(separator: "|")
            .map { trimSeparators(String($0)) }
            .filter { !$0.isEmpty && !looksLikeNoiseOrLabel($0) }
        return parts.isEmpty ? [value] : parts
    }

    private static func looksLikeNoiseOrLabel(_ segment: String) -> Bool {
        let lower = segment.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if isNoiseTag(lower) { return true }
        if lower.range(of: #"^(?:19|20)\d{2}$"#, options: .regularExpression) != nil { return true }
        if lower.range(of: #"\b(?:latest|new)\b.*\bsongs?\b"#, options: .regularExpression) != nil { return true }
        return false
    }

    private static func stripTrailingNoiseSuffixes(in value: String) -> String {
        var current = value
        let suffixPattern = #"(?:\s*[-–—|•]\s*|\s+)(?:official\s+(?:music\s+|lyric\s+|lyrics\s+)?(?:video|audio|mv|pv|visualizer|visualiser)|music\s+video|lyric\s+video|lyrics\s+video|lyrics?|full\s+(?:song|video|audio)|video\s+song|audio\s+only|mv|pv|hd|uhd|4k|1080p|720p|\d{2,3}\s*kbps|topic)$"#
        for _ in 0..<4 {
            let updated = replacing(pattern: suffixPattern, in: current, with: "", caseInsensitive: true)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if updated == current || updated.isEmpty { break }
            current = updated
        }
        return current
    }

    private static func extractCJKQuotedTitle(from value: String) -> ParsedMetadata? {
        let patterns = [
            #"『([^』]+)』"#,
            #"「([^」]+)」"#,
            #"《([^》]+)》"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let ns = value as NSString
            guard let match = regex.firstMatch(in: value, range: NSRange(location: 0, length: ns.length)),
                  match.numberOfRanges > 1 else { continue }
            let inner = trimSeparators(ns.substring(with: match.range(at: 1)))
            guard !inner.isEmpty else { continue }
            let outsideRaw = ns.replacingCharacters(in: match.range, with: " ")
            let outside = trimSeparators(collapseWhitespace(stripTrailingNoiseSuffixes(in: outsideRaw)))
            return ParsedMetadata(title: inner, artist: outside.isEmpty ? nil : outside)
        }
        return nil
    }

    private static func containsSpacedDash(_ value: String) -> Bool {
        value.range(of: #"\s+[-–—]\s+"#, options: .regularExpression) != nil
    }

    private static func splitArtistAndTitle(from value: String) -> ParsedMetadata? {
        guard let regex = try? NSRegularExpression(pattern: #"\s+[-–—]\s+"#) else { return nil }
        let ns = value as NSString
        let matches = regex.matches(in: value, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return nil }

        var parts: [String] = []
        var cursor = 0
        for match in matches {
            let segment = trimSeparators(ns.substring(with: NSRange(location: cursor, length: match.range.location - cursor)))
            if !segment.isEmpty { parts.append(segment) }
            cursor = match.range.location + match.range.length
        }
        let tail = trimSeparators(ns.substring(with: NSRange(location: cursor, length: ns.length - cursor)))
        if !tail.isEmpty { parts.append(tail) }

        while parts.count > 2, let last = parts.last, looksLikeNoiseOrLabel(last) {
            parts.removeLast()
        }
        guard parts.count >= 2 else { return nil }

        let left = parts[0]
        let right = parts.dropFirst().joined(separator: " - ")
        let featRegex = #"\b(?:ft|feat|featuring)\b\.?"#
        let leftHasFeat = left.range(of: featRegex, options: [.regularExpression, .caseInsensitive]) != nil
        let rightHasFeat = right.range(of: featRegex, options: [.regularExpression, .caseInsensitive]) != nil

        if rightHasFeat && !leftHasFeat {
            return ParsedMetadata(title: left, artist: right)
        }
        return ParsedMetadata(title: right, artist: left)
    }

    private static func collapseWhitespace(_ value: String) -> String {
        replacing(pattern: #"\s+"#, in: value, with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func trimSeparators(_ value: String) -> String {
        var current = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimChars = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—|/:•_"))
        current = current.trimmingCharacters(in: trimChars)
        return current
    }

    private static func replacing(pattern: String, in value: String, with template: String,
                                  caseInsensitive: Bool = false) -> String {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return value }
        let range = NSRange(location: 0, length: (value as NSString).length)
        return regex.stringByReplacingMatches(in: value, range: range, withTemplate: template)
    }
}
