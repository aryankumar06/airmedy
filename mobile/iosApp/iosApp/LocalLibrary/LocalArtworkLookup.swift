import Foundation
import UIKit

enum LocalArtworkLookup {
    struct SearchResult: Decodable, Equatable, Sendable {
        let trackName: String?
        let artistName: String?
        let artworkUrl100: String?
    }

    private struct SearchResponse: Decodable {
        let results: [SearchResult]
    }

    static func lookupKey(title: String, artists: String) -> String {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanArtists = usableArtistText(artists).lowercased()
        // SQLite binds UTF-8 C strings with length -1, so keep lookup keys free of NUL bytes.
        return "\(cleanTitle)\n\(cleanArtists)"
    }

    static func usableArtistText(_ artists: String) -> String {
        let trimmed = artists.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("Unknown artist") != .orderedSame else {
            return ""
        }
        return trimmed
    }

    /// Strips featured credits (`Ft.`, `Feat.`) when building the primary artist search query.
    static func primaryArtist(from artists: String) -> String {
        let clean = usableArtistText(artists)
        guard !clean.isEmpty else { return "" }
        let pattern = #"\s+(?:ft|feat|featuring)\b\.?.*$"#
        let primary = clean.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
            .split(separator: ",", maxSplits: 1)
            .first
            .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) } ?? clean
        return primary.isEmpty ? clean : primary
    }

    static func fetchArtworkData(
        title: String,
        artists: String,
        session: URLSession = .shared
    ) async -> Data? {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty, cleanTitle.caseInsensitiveCompare("Unknown song") != .orderedSame else {
            return nil
        }

        let artist = primaryArtist(from: artists)
        let term = artist.isEmpty ? cleanTitle : "\(cleanTitle) \(artist)"
        guard var components = URLComponents(string: "https://itunes.apple.com/search") else { return nil }
        components.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "5")
        ]
        guard let searchURL = components.url else { return nil }

        var request = URLRequest(url: searchURL)
        request.timeoutInterval = 12

        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
            let decoded = try JSONDecoder().decode(SearchResponse.self, from: data)
            guard let match = bestMatchArtworkURLs(from: decoded.results, title: cleanTitle, artists: artists) else {
                return nil
            }
            return try await downloadValidImage(from: match.highRes, fallback: match.original, session: session)
        } catch is CancellationError {
            return nil
        } catch {
            return nil
        }
    }

    static func bestMatchArtworkURL(from results: [SearchResult], title: String, artists: String) -> URL? {
        bestMatchArtworkURLs(from: results, title: title, artists: artists)?.highRes
    }

    private static func bestMatchArtworkURLs(
        from results: [SearchResult],
        title: String,
        artists: String
    ) -> (highRes: URL, original: URL?)? {
        let targetTitle = normalizedComparisonText(title)
        let targetTitleTokens = normalizedTokens(title)
        guard !targetTitle.isEmpty, !targetTitleTokens.isEmpty else { return nil }

        let targetPrimaryArtist = primaryArtist(from: artists)
        let targetArtistTokens = normalizedTokens(targetPrimaryArtist.isEmpty ? artists : targetPrimaryArtist)

        for candidate in results {
            guard let candidateTitleRaw = candidate.trackName,
                  let artworkRaw = candidate.artworkUrl100,
                  !artworkRaw.isEmpty else { continue }

            let candidateStripped = candidateTitleRaw.replacingOccurrences(
                of: #"\s*[\(\[].*?[\)\]]\s*$"#,
                with: "",
                options: .regularExpression
            )
            let candTitle = normalizedComparisonText(candidateTitleRaw)
            let candBaseTitle = normalizedComparisonText(candidateStripped)
            let candTitleTokens = normalizedTokens(candidateStripped.isEmpty ? candidateTitleRaw : candidateStripped)

            let exactTitleMatch = candTitle == targetTitle || candBaseTitle == targetTitle
            let subsetTitleMatch = targetTitleTokens.count >= 2 && targetTitleTokens.allSatisfy { candTitleTokens.contains($0) }

            if targetArtistTokens.isEmpty {
                // Without an artist name, require an exact normalized title match to avoid unrelated covers.
                guard exactTitleMatch else { continue }
            } else {
                guard exactTitleMatch || subsetTitleMatch else { continue }
                let candArtistTokens = normalizedTokens(candidate.artistName ?? "")
                let meaningfulTargetTokens = targetArtistTokens.filter { $0.count >= 2 }
                let matchingArtistTokens = meaningfulTargetTokens.filter { candArtistTokens.contains($0) }
                let joinedCandidate = "\(candidateTitleRaw) \(candidate.artistName ?? "")".lowercased()
                let hasExactPrimaryFallback = meaningfulTargetTokens.contains { joinedCandidate.contains($0) }
                guard !matchingArtistTokens.isEmpty || hasExactPrimaryFallback else { continue }
            }

            let originalURL = URL(string: artworkRaw)
            if let highRes = highResolutionArtworkURL(from: artworkRaw) {
                return (highRes, originalURL == highRes ? nil : originalURL)
            }
            if let originalURL {
                return (originalURL, nil)
            }
        }
        return nil
    }

    static func highResolutionArtworkURL(from urlString: String) -> URL? {
        let upgraded = urlString.replacingOccurrences(
            of: #"/\d+x\d+bb(\.[a-zA-Z0-9]+)$"#,
            with: "/600x600bb$1",
            options: .regularExpression
        )
        return URL(string: upgraded)
    }

    static func normalizedImageData(from rawData: Data, maxPixelDimension: CGFloat = 1024) -> Data? {
        guard let image = UIImage(data: rawData) else { return nil }
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }

        let pixelWidth = size.width * image.scale
        let pixelHeight = size.height * image.scale
        let maxSide = max(pixelWidth, pixelHeight)

        let targetImage: UIImage
        if maxSide > maxPixelDimension {
            let ratio = maxPixelDimension / maxSide
            let targetSize = CGSize(width: floor(pixelWidth * ratio), height: floor(pixelHeight * ratio))
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
            targetImage = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
        } else {
            targetImage = image
        }
        return targetImage.jpegData(compressionQuality: 0.88)
    }

    private static func downloadValidImage(from primaryURL: URL, fallback: URL?, session: URLSession) async throws -> Data? {
        for url in [primaryURL, fallback].compactMap({ $0 }) {
            var request = URLRequest(url: url)
            request.timeoutInterval = 12
            if let (data, response) = try? await session.data(for: request),
               (response as? HTTPURLResponse)?.statusCode == 200,
               let normalized = normalizedImageData(from: data) {
                return normalized
            }
        }
        return nil
    }

    private static func normalizedComparisonText(_ text: String) -> String {
        normalizedTokens(text).joined(separator: " ")
    }

    private static func normalizedTokens(_ text: String) -> [String] {
        let folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        return folded
            .lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }
}
