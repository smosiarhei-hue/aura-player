import Foundation
import Observation

extension Notification.Name {
    static let didUpdateCustomLyrics = Notification.Name("sonivo.didUpdateCustomLyrics")
}

// MARK: - Synchronized Lyrics Service (Custom -> LRCLIB -> LRC -> cache -> static fallback)

@Observable
@MainActor
final class LyricsService {
    static let shared = LyricsService()

    private var cache: [String: Lyrics] = [:]

    func invalidateCache() {
        cache.removeAll()
    }

    private struct TrackDetail: Codable {
        let id: Int?
        let trackName: String?
        let artistName: String?
        let plainLyrics: String?
        let syncedLyrics: String?
        let duration: Double?
    }

    /// Parallel retrieval, deterministic recording-aware selection:
    /// user text → Yandex LRC by exact track ID → verified RichSync/subtitles
    /// → verified LRCLIB → official/plain text. No estimated word timings.
    func fetchLyrics(for track: Track) async throws -> Lyrics {
        let key = cacheKey(for: track)

        // 0. User-provided custom lyrics have top priority
        if let custom = getCustomLyrics(for: track) {
            cache[key] = custom
            return custom
        }

        if let cached = cache[key] {
            return cached
        }

        // Fetch sources concurrently for optimal speed, reliability, and coverage
        async let amllTask = AMLLTTMLClient.fetch(for: track)
        async let musixmatchTask = fetchMusixmatchLyrics(for: track)
        async let yandexTask = fetchYandexLyrics(for: track)
        async let lrcTask = fetchLRCLib(for: track)
        async let geniusTask = fetchGeniusLyrics(for: track)

        let yandexLyrics = await yandexTask
        // Exact catalog track ID wins over third-party timestamps for another edit.
        // Upgrade line-only Yandex LRC to verified AMLL syllable TTML when texts agree.
        if let yandexLyrics, yandexLyrics.isSynchronized {
            if !yandexLyrics.hasDynamicWordTimings,
               let amll = await amllTask,
               amll.isSynchronized,
               LyricsMatchPolicy.agreesWithOfficialText(amll, official: yandexLyrics) {
                cache[key] = amll
                return amll
            }
            cache[key] = yandexLyrics
            return yandexLyrics
        }
        let musixmatchResult = await musixmatchTask
        let lrcResult = await lrcTask
        let amllResult = await amllTask
        let amllLyrics = amllResult.flatMap {
            LyricsMatchPolicy.agreesWithOfficialText($0, official: yandexLyrics) ? $0 : nil
        }
        let musixmatchLyrics = musixmatchResult.flatMap {
            LyricsMatchPolicy.agreesWithOfficialText($0, official: yandexLyrics) ? $0 : nil
        }
        let lrcLyrics = lrcResult.flatMap {
            LyricsMatchPolicy.agreesWithOfficialText($0, official: yandexLyrics) ? $0 : nil
        }

        // Verified AMLL syllable TTML takes precedence when official Yandex LRC is absent.
        if let amllLyrics, amllLyrics.hasDynamicWordTimings {
            cache[key] = amllLyrics
            return amllLyrics
        }

        // Verified source words are a fallback when catalog LRC is unavailable.
        if let musixmatchLyrics, musixmatchLyrics.hasDynamicWordTimings {
            cache[key] = musixmatchLyrics
            return musixmatchLyrics
        }

        if let amllLyrics, amllLyrics.isSynchronized {
            cache[key] = amllLyrics
            return amllLyrics
        }

        // 3. Musixmatch line-synchronized subtitle fallback.
        if let musixmatchLyrics, musixmatchLyrics.isSynchronized {
            cache[key] = musixmatchLyrics
            return musixmatchLyrics
        }

        // 4. If LRCLIB has synchronized lyrics, prioritize it for dynamic karaoke animation
        if let lrcLyrics, lrcLyrics.isSynchronized {
            cache[key] = lrcLyrics
            return lrcLyrics
        }

        // 5. Official Yandex full text lyrics (authoritative and complete)
        if let yandexLyrics, !yandexLyrics.lines.isEmpty {
            cache[key] = yandexLyrics
            return yandexLyrics
        }

        let geniusResult = await geniusTask
        let geniusLyrics = geniusResult.flatMap {
            LyricsMatchPolicy.agreesWithOfficialText($0, official: yandexLyrics) ? $0 : nil
        }
        // 6. Genius full text lyrics
        if let geniusLyrics, !geniusLyrics.lines.isEmpty {
            cache[key] = geniusLyrics
            return geniusLyrics
        }

        // 7. LRCLIB plain lyrics
        if let lrcLyrics, !lrcLyrics.lines.isEmpty {
            cache[key] = lrcLyrics
            return lrcLyrics
        }

        // 8. Embedded ID3 static lyrics
        if let staticText = track.lyricsText, !staticText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let lyrics = staticLyrics(from: staticText, track: track)
            cache[key] = lyrics
            return lyrics
        }

        throw URLError(.resourceUnavailable)
    }

    private func fetchMusixmatchLyrics(for track: Track) async -> Lyrics? {
        let settings = MusixmatchSettings.shared

        // Preferred path: the app sends only artist/title to our HTTPS proxy.
        // The Musixmatch partner key never leaves the server.
        if let proxyURL = settings.proxyBaseURL,
           let lyrics = await MusixmatchProxyClient(baseURL: proxyURL).fetchLyrics(for: track) {
            return lyrics
        }

        // Backward-compatible fallback for existing direct partner-key setups.
        let apiKey = settings.apiKey
        guard !apiKey.isEmpty else { return nil }
        return await MusixmatchClient(apiKey: apiKey).fetchLyrics(for: track)
    }

    private func fetchYandexLyrics(for track: Track) async -> Lyrics? {
        var ymId = LyricsMatchPolicy.yandexID(fileName: track.fileName) ?? ""
        if ymId.isEmpty {
            ymId = await searchYandexTrackId(for: track) ?? ""
        }
        guard !ymId.isEmpty else { return nil }

        let cleanId = ymId.contains(":") ? (ymId.components(separatedBy: ":").first ?? ymId) : ymId
        if let synchronized = await fetchYandexSynchronizedLyrics(track: track, trackID: cleanId) {
            return synchronized
        }
        guard !Task.isCancelled else { return nil }
        guard let url = URL(string: YandexMusicService.apiBase + "/tracks/\(cleanId)/supplement") else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        let token = YandexMusicService.shared.token
        request.setValue("OAuth " + token, forHTTPHeaderField: "Authorization")
        request.setValue("ru", forHTTPHeaderField: "Accept-Language")
        request.setValue("YandexMusic/2024.1", forHTTPHeaderField: "User-Agent")
        request.setValue("com.yandex.mobile.music", forHTTPHeaderField: "X-Yandex-Music-Client")

        guard let (data, response) = try? await YandexMusicService.shared.sessionData(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }

        struct YMSupplementResponse: Decodable {
            struct Result: Decodable {
                struct LyricsData: Decodable {
                    let id: Int?
                    let lyrics: String?
                    let fullLyrics: String?
                    let hasRights: Bool?
                    let syncType: String?
                    let lrcLyrics: String?
                    let lrc: String?
                }
                let lyrics: LyricsData?
            }
            let result: Result?
        }

        guard let decoded = try? JSONDecoder().decode(YMSupplementResponse.self, from: data),
              let lyricsData = decoded.result?.lyrics else {
            return nil
        }

        // 1. Check for synchronized LRC lyrics
        if let lrcText = lyricsData.lrcLyrics ?? lyricsData.lrc, !lrcText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = LRCParser.parse(lrcText, sourceName: "Яндекс Музыка")
            if !parsed.lines.isEmpty {
                return LyricsMatchPolicy.validatedTimings(Lyrics(title: track.title, artist: track.artist, lines: parsed.lines, isSyllable: parsed.isSyllable, offset: parsed.offset, sourceName: "Яндекс Музыка"), duration: track.duration)
            }
        }

        // 2. Check for full text lyrics
        if let rawText = lyricsData.fullLyrics ?? lyricsData.lyrics, !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return staticLyrics(from: rawText, track: track, sourceName: "Яндекс Музыка")
        }

        return nil
    }

    private func fetchYandexSynchronizedLyrics(track: Track, trackID: String) async -> Lyrics? {
        guard let request = YandexLyricsRequest.request(base: YandexMusicService.apiBase,
            trackID: trackID, token: YandexMusicService.shared.token,
            timestamp: Int(Date().timeIntervalSince1970)) else { return nil }
        struct Response: Decodable {
            struct Result: Decodable { let downloadUrl: String? }
            let result: Result?
        }
        guard let (data, response) = try? await YandexMusicService.shared.sessionData(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              !Task.isCancelled,
              let payload = try? JSONDecoder().decode(Response.self, from: data),
              let rawURL = payload.result?.downloadUrl,
              let url = URL(string: rawURL), url.scheme == "https", url.host != nil else { return nil }
        // CDN download intentionally has NO OAuth header. Never log/store signed URLs.
        var download = URLRequest(url: url)
        download.timeoutInterval = 12
        guard let (body, result) = try? await URLSession.shared.data(for: download),
              (result as? HTTPURLResponse)?.statusCode == 200,
              !Task.isCancelled, body.count <= 2_000_000,
              let text = String(data: body, encoding: .utf8) else { return nil }
        let parsed = LRCParser.parse(text, sourceName: "Яндекс Музыка")
        let lyrics = LyricsMatchPolicy.validatedTimings(Lyrics(title: track.title, artist: track.artist,
            lines: parsed.lines, isSyllable: parsed.isSyllable, offset: parsed.offset,
            sourceName: parsed.sourceName), duration: track.duration)
        return lyrics.isSynchronized ? lyrics : nil
    }

    private func searchYandexTrackId(for track: Track) async -> String? {
        guard LyricsMatchPolicy.knownArtist(track.artist), !track.title.isEmpty else { return nil }
        let results = await YandexMusicService.shared.searchAll(query: "\(track.artist) \(track.title)")
        return results.tracks.first { item in
            !item.id.isEmpty && LyricsMatchPolicy.matches(title: track.title, artist: track.artist,
                candidateTitle: item.title, candidateArtist: item.artistName)
                && LyricsMatchPolicy.durationMatches(track.duration, item.duration)
        }?.id
    }

    private func fetchLRCLib(for track: Track) async -> Lyrics? {
        let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !artist.isEmpty, !title.isEmpty else { return nil }

        var plainFallback: Lyrics?
        // First prefer the exact recording/duration. Keep a plain fallback while
        // continuing the search for genuine matching timing, not the first hit.
        if let detail = await requestLRCLibGet(artist: artist, title: title, duration: track.duration > 0 ? Int(track.duration) : nil),
           let lyrics = convertLRCLibDetail(detail, track: track) {
            if lyrics.isSynchronized { return lyrics }
            plainFallback = lyrics
        }
        if track.duration > 0,
           let detail = await requestLRCLibGet(artist: artist, title: title, duration: nil),
           let lyrics = convertLRCLibDetail(detail, track: track) {
            if lyrics.isSynchronized { return lyrics }
            plainFallback = plainFallback ?? lyrics
        }
        if let detail = await searchLRCLibBest(for: track), let lyrics = convertLRCLibDetail(detail, track: track) {
            if lyrics.isSynchronized { return lyrics }
            plainFallback = plainFallback ?? lyrics
        }
        return plainFallback
    }

    private func requestLRCLibGet(artist: String, title: String, duration: Int?) async -> TrackDetail? {
        var components = URLComponents(string: "https://lrclib.net/api/get")
        var items = [
            URLQueryItem(name: "artist_name", value: artist),
            URLQueryItem(name: "track_name", value: title)
        ]
        if let duration, duration > 0 {
            items.append(URLQueryItem(name: "duration", value: "\(duration)"))
        }
        components?.queryItems = items
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.setValue("SonivoPlayer/1.0 (https://github.com/smosiarhei-hue/aura-player)", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let detail = try? JSONDecoder().decode(TrackDetail.self, from: data) else {
            return nil
        }
        return detail
    }

    private func searchLRCLibBest(for track: Track) async -> TrackDetail? {
        let title = track.title
        let artist = track.artist
        var components = URLComponents(string: "https://lrclib.net/api/search")
        components?.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: artist)
        ]
        guard let url = components?.url else { return nil }

        var request = URLRequest(url: url)
        request.setValue("SonivoPlayer/1.0 (https://github.com/smosiarhei-hue/aura-player)", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let list = try? JSONDecoder().decode([TrackDetail].self, from: data) else {
            return nil
        }

        let matching = list.filter {
            LyricsMatchPolicy.matches(title: title, artist: artist, candidateTitle: $0.trackName, candidateArtist: $0.artistName)
        }
        return matching.sorted { lhs, rhs in
            let leftTimed = LyricsMatchPolicy.durationMatches(track.duration, lhs.duration) && !(lhs.syncedLyrics ?? "").isEmpty
            let rightTimed = LyricsMatchPolicy.durationMatches(track.duration, rhs.duration) && !(rhs.syncedLyrics ?? "").isEmpty
            if leftTimed != rightTimed { return leftTimed }
            return abs((lhs.duration ?? .greatestFiniteMagnitude) - track.duration)
                < abs((rhs.duration ?? .greatestFiniteMagnitude) - track.duration)
        }.first
    }

    private func convertLRCLibDetail(_ detail: TrackDetail, track: Track) -> Lyrics? {
        guard LyricsMatchPolicy.matches(title: track.title, artist: track.artist,
            candidateTitle: detail.trackName, candidateArtist: detail.artistName) else { return nil }
        if let synced = detail.syncedLyrics, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = LRCParser.parse(synced, sourceName: "LRCLIB")
            if !parsed.lines.isEmpty {
                let result = Lyrics(
                    title: detail.trackName ?? track.title,
                    artist: detail.artistName ?? track.artist,
                    lines: parsed.lines,
                    isSyllable: parsed.isSyllable,
                    offset: parsed.offset,
                    sourceName: "LRCLIB"
                )
                return LyricsMatchPolicy.durationMatches(track.duration, detail.duration)
                    ? LyricsMatchPolicy.validatedTimings(result, duration: track.duration)
                    : LyricsMatchPolicy.plain(result)
            }
        }
        if let plain = detail.plainLyrics, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return staticLyrics(from: plain, track: track, sourceName: "LRCLIB")
        }
        return nil
    }

    private func fetchGeniusLyrics(for track: Track) async -> Lyrics? {
        let artist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = track.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return nil }

        let query = (artist.isEmpty || artist == "Неизвестный исполнитель")
            ? title
            : "\(artist) \(title)"

        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let searchURL = URL(string: "https://genius.com/api/search/multi?q=\(encoded)") else {
            return nil
        }

        var searchReq = URLRequest(url: searchURL)
        searchReq.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        searchReq.setValue("application/json", forHTTPHeaderField: "Accept")

        guard let (searchData, searchResp) = try? await URLSession.shared.data(for: searchReq),
              (searchResp as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }

        struct GeniusSearchResponse: Decodable {
            struct Response: Decodable {
                struct Section: Decodable {
                    let type: String?
                    struct Hit: Decodable {
                        struct Result: Decodable {
                            let path: String?
                            let title: String?
                            struct Artist: Decodable { let name: String? }
                            let primary_artist: Artist?
                        }
                        let result: Result?
                    }
                    let hits: [Hit]?
                }
                let sections: [Section]?
            }
            let response: Response?
        }

        guard let decoded = try? JSONDecoder().decode(GeniusSearchResponse.self, from: searchData),
              let sections = decoded.response?.sections else {
            return nil
        }

        var songPath: String?
        for section in sections where section.type == "song" || section.type == "top_hit" {
            for hit in section.hits ?? [] {
                guard let result = hit.result, let path = result.path, path.hasPrefix("/"),
                      LyricsMatchPolicy.matches(title: title, artist: artist,
                        candidateTitle: result.title, candidateArtist: result.primary_artist?.name) else { continue }
                songPath = path
                break
            }
            if songPath != nil { break }
        }

        guard let path = songPath, let pageURL = URL(string: "https://genius.com\(path)") else {
            return nil
        }

        var pageReq = URLRequest(url: pageURL)
        pageReq.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")

        guard let (pageData, pageResp) = try? await URLSession.shared.data(for: pageReq),
              (pageResp as? HTTPURLResponse)?.statusCode == 200,
              let html = String(data: pageData, encoding: .utf8) else {
            return nil
        }

        let extracted = parseGeniusHTML(html)
        guard !extracted.isEmpty else { return nil }

        return staticLyrics(from: extracted, track: track, sourceName: "Genius")
    }

    private func parseGeniusHTML(_ html: String) -> String {
        let marker = "data-lyrics-container=\"true\""
        var containers: [String] = []
        var searchStart = html.startIndex

        while let markerRange = html.range(of: marker, range: searchStart..<html.endIndex) {
            // Find opening tag '>'
            guard let tagEnd = html.range(of: ">", range: markerRange.upperBound..<html.endIndex) else {
                break
            }

            var depth = 1
            var cursor = tagEnd.upperBound
            let contentStart = cursor

            while cursor < html.endIndex && depth > 0 {
                let remaining = cursor..<html.endIndex
                let nextOpen = html.range(of: "<div", range: remaining)
                let nextClose = html.range(of: "</div>", range: remaining)

                guard let closeRange = nextClose else { break }

                if let openRange = nextOpen, openRange.lowerBound < closeRange.lowerBound {
                    depth += 1
                    cursor = openRange.upperBound
                } else {
                    depth -= 1
                    if depth == 0 {
                        let containerContent = String(html[contentStart..<closeRange.lowerBound])
                        containers.append(containerContent)
                        searchStart = closeRange.upperBound
                        break
                    }
                    cursor = closeRange.upperBound
                }
            }

            if depth > 0 {
                searchStart = tagEnd.upperBound
            }
        }

        guard !containers.isEmpty else { return "" }

        var raw = containers.joined(separator: "\n")
        // Strip data-exclude-from-selection blocks (header titles, ads, comments)
        raw = raw.replacingOccurrences(
            of: #"(?s)<div[^>]*data-exclude-from-selection="true"[^>]*>.*?</div>"#,
            with: "",
            options: .regularExpression
        )
        raw = raw.replacingOccurrences(of: #"<br\s*/?>"#, with: "\n", options: .regularExpression)
        raw = raw.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        raw = raw.replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&#x27;", with: "'")

        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func staticLyrics(from text: String, track: Track, sourceName: String = "Встроенный текст") -> Lyrics {
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .map { LyricsLine(text: $0, startTime: 0, endTime: nil, words: nil) }
        return Lyrics(title: track.title, artist: track.artist, lines: lines, isSyllable: false, sourceName: sourceName)
    }

    private func cacheKey(for track: Track) -> String {
        let identity = LyricsMatchPolicy.yandexID(fileName: track.fileName) ?? track.id.uuidString
        let seconds = track.duration.isFinite ? Int(max(0, track.duration).rounded()) : 0
        return "lyrics_v3|\(identity)|\(LyricsMatchPolicy.normalized(track.title))|\(LyricsMatchPolicy.normalized(track.artist))|\(seconds)"
    }

    private func legacyCacheKey(for track: Track) -> String {
        let ymId = PlayerCore.yandexTrackID(from: track)
        if !ymId.isEmpty {
            return "ym_\(ymId)"
        }
        let cleanTitle = track.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanArtist = track.artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !cleanTitle.isEmpty && !cleanArtist.isEmpty {
            return "\(cleanTitle)|\(cleanArtist)"
        }
        return "track_\(track.id.uuidString)"
    }

    // MARK: - Пользовательский текст (Обычный и Динамический LRC)

    func getCustomLyrics(for track: Track) -> Lyrics? {
        let key = "custom_lyrics_\(track.id.uuidString)"
        if let text = UserDefaults.standard.string(forKey: key), !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return parseCustomLyrics(text, track: track)
        }

        let fallbackKey = "custom_lyrics_\(cacheKey(for: track))"
        if let fallbackText = UserDefaults.standard.string(forKey: fallbackKey), !fallbackText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return parseCustomLyrics(fallbackText, track: track)
        }

        let legacyKey = "custom_lyrics_\(legacyCacheKey(for: track))"
        if let text = UserDefaults.standard.string(forKey: legacyKey), !text.isEmpty {
            return parseCustomLyrics(text, track: track)
        }
        return nil
    }

    func parseCustomLyrics(_ rawText: String, track: Track) -> Lyrics {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)

        // 0. Проверяем, содержит ли текст формат Apple Music / AMLL TTML
        if trimmed.contains("<tt") && trimmed.contains("</tt>") {
            let parsed = TTMLParser.parse(trimmed, title: track.title, artist: track.artist, sourceName: "Пользовательский (TTML)")
            if parsed.isSynchronized {
                return LyricsMatchPolicy.validatedTimings(parsed, duration: track.duration)
            }
        }

        // 1. Проверяем, содержит ли текст таймкоды LRC формата [mm:ss.xx]
        if trimmed.contains("[") && trimmed.contains("]") {
            let parsed = LRCParser.parse(trimmed, sourceName: "Пользовательский (LRC)")
            if parsed.isSynchronized {
                let legacyDynamic = UserDefaults.standard.bool(forKey: "custom_lyrics_dynamic_\(track.id.uuidString)")
                if legacyDynamic && LyricsMatchPolicy.isLegacyEstimatedLRC(parsed, duration: track.duration) {
                    return LyricsMatchPolicy.plain(parsed)
                }
                return LyricsMatchPolicy.validatedTimings(parsed, duration: track.duration)
            }
        }

        // Plain text is never assigned guessed song timestamps, even if an old
        // 'dynamic' preference was saved. Only explicit LRC tags enable karaoke.
        return staticLyrics(from: trimmed, track: track, sourceName: "Пользовательский текст")
    }

    func saveCustomLyrics(text: String, isDynamic: Bool, for track: Track) {
        let key = "custom_lyrics_\(track.id.uuidString)"
        let fallbackKey = "custom_lyrics_\(cacheKey(for: track))"
        let dynamicKey = "custom_lyrics_dynamic_\(track.id.uuidString)"

        UserDefaults.standard.set(text, forKey: key)
        UserDefaults.standard.set(text, forKey: fallbackKey)
        UserDefaults.standard.set(isDynamic, forKey: dynamicKey)

        let parsed = parseCustomLyrics(text, track: track)
        cache[cacheKey(for: track)] = parsed
        NotificationCenter.default.post(name: .didUpdateCustomLyrics, object: track.id)
    }

    func removeCustomLyrics(for track: Track) {
        let key = "custom_lyrics_\(track.id.uuidString)"
        let fallbackKey = "custom_lyrics_\(cacheKey(for: track))"
        let dynamicKey = "custom_lyrics_dynamic_\(track.id.uuidString)"

        UserDefaults.standard.removeObject(forKey: key)
        UserDefaults.standard.removeObject(forKey: fallbackKey)
        UserDefaults.standard.removeObject(forKey: "custom_lyrics_\(legacyCacheKey(for: track))")
        UserDefaults.standard.removeObject(forKey: dynamicKey)
        cache.removeValue(forKey: cacheKey(for: track))
        NotificationCenter.default.post(name: .didUpdateCustomLyrics, object: track.id)
    }
}
