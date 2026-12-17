import Foundation

/// Fetches verified syllable/duet/background-vocal TTML lyrics from the open AMLL TTML Database
/// (`Steve-xmh/amll-ttml-db`) by matching Apple Music catalog track IDs via iTunes Search API.
nonisolated enum AMLLTTMLClient {
    private nonisolated struct ITunesSearchResponse: Decodable, Sendable {
        let results: [ITunesTrack]
    }

    private nonisolated struct ITunesTrack: Decodable, Sendable {
        let trackId: Int?
        let trackName: String?
        let artistName: String?
        let trackTimeMillis: Double?
    }

    static func fetch(for track: Track) async -> Lyrics? {
        let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let artist = LyricsMatchPolicy.principalArtist(track.artist)
        guard !title.isEmpty, LyricsMatchPolicy.knownArtist(artist) else { return nil }

        guard let adamId = await lookupVerifiedAppleTrackID(title: title, artist: artist, duration: track.duration) else {
            return nil
        }

        guard let ttmlURL = URL(string: "https://raw.githubusercontent.com/Steve-xmh/amll-ttml-db/main/am-lyrics/\(adamId).ttml") else {
            return nil
        }
        var request = URLRequest(url: ttmlURL)
        request.timeoutInterval = 3.5
        request.cachePolicy = .returnCacheDataElseLoad

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              data.count <= 512_000,
              let xml = String(data: data, encoding: .utf8),
              xml.contains("<tt") else {
            return nil
        }

        let parsed = TTMLParser.parse(xml, title: track.title, artist: track.artist, sourceName: "AMLL TTML")
        guard parsed.isSynchronized else { return nil }
        return LyricsMatchPolicy.validatedTimings(parsed, duration: track.duration)
    }

    private static func lookupVerifiedAppleTrackID(title: String, artist: String, duration: Double) async -> Int? {
        var components = URLComponents(string: "https://itunes.apple.com/search")
        components?.queryItems = [
            URLQueryItem(name: "term", value: "\(artist) \(title)"),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "5")
        ]
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 2.5
        request.cachePolicy = .returnCacheDataElseLoad

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              data.count <= 128_000,
              let decoded = try? JSONDecoder().decode(ITunesSearchResponse.self, from: data) else {
            return nil
        }

        for candidate in decoded.results {
            guard let id = candidate.trackId, id > 0 else { continue }
            guard LyricsMatchPolicy.matches(
                title: title,
                artist: artist,
                candidateTitle: candidate.trackName,
                candidateArtist: candidate.artistName
            ) else { continue }
            let candidateSec = candidate.trackTimeMillis.map { $0 / 1000.0 }
            if duration > 1, !LyricsMatchPolicy.durationMatches(duration, candidateSec) {
                continue
            }
            return id
        }
        return nil
    }
}
