import SwiftUI
import UIKit
import WebKit

/// Offline AMLL (`@applemusic-like-lyrics/core` + `@applemusic-like-lyrics/lyric`) renderer bridge.
/// Transport, audio clock, and playback ownership stay strictly with Sonivo.
struct AMLLLyricsView: UIViewRepresentable {
    let lyrics: Lyrics
    let player: ActivePlayerPresentation
    @Binding var failed: Bool
    var artworkImage: UIImage? = nil
    var bassEnergy: CGFloat = 0
    var showsMeshBackground: Bool = false
    var bottomPadding: CGFloat = 96
    var onTapEmpty: (() -> Void)? = nil
    var onUserScroll: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: "sonivoLyrics")
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = context.coordinator
        web.isOpaque = false
        web.backgroundColor = .clear
        web.scrollView.backgroundColor = .clear
        web.scrollView.isScrollEnabled = false
        web.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.webView = web
        if let url = Bundle.main.url(forResource: "SonivoAMLL", withExtension: "html") {
            web.loadFileURL(url, allowingReadAccessTo: url)
        } else {
            Task { @MainActor in failed = true }
        }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.pushImmediateIfReady(web)
    }

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.stopped = true
        coordinator.poll?.cancel()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "sonivoLyrics")
        web.navigationDelegate = nil
        web.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: AMLLLyricsView
        weak var webView: WKWebView?
        var stopped = false
        var pageReady = false
        var syncInFlight = false
        var pendingImmediate = false
        var poll: Task<Void, Never>?
        var sentLyricsKey = ""
        var cachedArtworkID: ObjectIdentifier?
        var cachedArtworkDataURL = ""
        var sentArtworkDataURL: String?
        var lastSentTimeSec: Double?
        var lastSyncWallTime: TimeInterval = 0

        init(_ parent: AMLLLyricsView) { self.parent = parent }

        func fallback() {
            guard !stopped else { return }
            stopped = true
            poll?.cancel()
            parent.failed = true
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fallback() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fallback() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fallback() }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard !stopped, message.frameInfo.isMainFrame else { return }
            if let dict = message.body as? [String: Any], let type = dict["type"] as? String {
                switch type {
                case "seek":
                    if let sec = (dict["sec"] as? NSNumber)?.doubleValue, sec.isFinite {
                        Haptics.tap(.light)
                        parent.player.seek(to: LyricsPlaybackClock.seekTime(lineStart: sec))
                    }
                case "tapEmpty":
                    parent.onTapEmpty?()
                case "scroll":
                    parent.onUserScroll?()
                case "error":
                    fallback()
                default:
                    break
                }
                return
            }
            if message.body as? String == "error" {
                fallback()
                return
            }
            if let i = message.body as? Int, parent.lyrics.lines.indices.contains(i) {
                Haptics.tap(.light)
                parent.player.seek(to: LyricsPlaybackClock.seekTime(lineStart: parent.lyrics.lines[i].startTime))
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            pageReady = true
            sentLyricsKey = ""
            sentArtworkDataURL = nil
            lastSentTimeSec = nil
            poll?.cancel()
            sync(webView)
        }

        func pushImmediateIfReady(_ web: WKWebView) {
            guard !stopped, pageReady else { return }
            if syncInFlight {
                pendingImmediate = true
                return
            }
            poll?.cancel()
            sync(web)
        }

        private func sync(_ web: WKWebView) {
            guard !stopped, pageReady else { return }
            if syncInFlight {
                pendingImmediate = true
                return
            }
            syncInFlight = true
            pendingImmediate = false

            let player = parent.player
            let rawTime = LyricsPlaybackClock.time(for: player)
            let currentSec = LyricsTimingStandard.position(rawTime)
            let active = player.isPlaying && !player.isBuffering
            let now = ProcessInfo.processInfo.systemUptime

            let isSeek: Bool
            if let prev = lastSentTimeSec {
                let expected = prev + (active ? max(0, now - lastSyncWallTime) : 0)
                isSeek = abs(currentSec - expected) > 0.38
            } else {
                isSeek = true
            }
            lastSentTimeSec = currentSec
            lastSyncWallTime = now

            let rawSize = SettingsStore.shared.lyricsFontSize
            let clampedSize = rawSize.isFinite ? min(56, max(28, rawSize * 0.80)) : 36

            var payload: [String: Any] = [
                "ms": currentSec * 1000,
                "active": active,
                "seek": isSeek,
                "size": clampedSize,
                "bottomPad": Double(max(0, parent.bottomPadding)),
                "showBg": parent.showsMeshBackground,
                "bass": Double(min(1, max(0, parent.bassEnergy))),
                "fps": ProcessInfo.processInfo.isLowPowerModeEnabled ? 20 : 30
            ]

            let lyrics = parent.lyrics
            let lyricsKey = "\(lyrics.lines.count)|\(lyrics.lines.first?.id.uuidString ?? "")|\(lyrics.lines.last?.id.uuidString ?? "")|\(lyrics.sourceName)|\(lyrics.rawTTML?.count ?? 0)"
            if lyricsKey != sentLyricsKey {
                let rows = makeRows()
                let rawTTML = lyrics.rawTTML
                if rows.isEmpty && (rawTTML?.isEmpty ?? true) {
                    syncInFlight = false
                    fallback()
                    return
                }
                payload["key"] = lyricsKey
                payload["source"] = lyrics.sourceName
                payload["rows"] = rows
                if let rawTTML, !rawTTML.isEmpty {
                    payload["ttml"] = rawTTML
                }
                sentLyricsKey = lyricsKey
            }

            let currentDataURL = artworkDataURL(for: parent.artworkImage)
            if sentArtworkDataURL != currentDataURL {
                payload["album"] = currentDataURL
                sentArtworkDataURL = currentDataURL
            }

            // Structured arguments keep arbitrary lyric text out of executable code.
            let code = "window.sonivoSync(payload); return true;"
            web.callAsyncJavaScript(code, arguments: ["payload": payload], in: nil, in: .page) { [weak self, weak web] result in
                guard let self, let web, !self.stopped else { return }
                self.syncInFlight = false
                if case .failure = result {
                    self.fallback()
                    return
                }
                if self.pendingImmediate {
                    self.pendingImmediate = false
                    self.sync(web)
                    return
                }
                let intervalMs = active ? 50 : 120
                self.poll?.cancel()
                self.poll = Task { @MainActor [weak self, weak web] in
                    try? await Task.sleep(for: .milliseconds(intervalMs))
                    guard !Task.isCancelled, let self, let web, !self.stopped else { return }
                    self.sync(web)
                }
            }
        }

        private func artworkDataURL(for image: UIImage?) -> String {
            guard let image else {
                cachedArtworkID = nil
                cachedArtworkDataURL = ""
                return ""
            }
            let id = ObjectIdentifier(image)
            if cachedArtworkID == id {
                return cachedArtworkDataURL
            }
            let targetSize = CGSize(width: 240, height: 240)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1.0
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
            let resized = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
            let url = resized.jpegData(compressionQuality: 0.78)
                .map { "data:image/jpeg;base64,\($0.base64EncodedString())" } ?? ""
            cachedArtworkID = id
            cachedArtworkDataURL = url
            return url
        }

        private func makeRows() -> [[String: Any]] {
            struct IndexedItem {
                let line: LyricsLine
                let trimmed: String
                var markerEnd: TimeInterval?
            }

            var items: [IndexedItem] = []
            for line in parent.lyrics.lines {
                let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty {
                    if let lastIdx = items.indices.last,
                       line.startTime.isFinite,
                       line.startTime > items[lastIdx].line.startTime {
                        let existing = items[lastIdx].markerEnd
                        items[lastIdx].markerEnd = existing.map { min($0, line.startTime) } ?? line.startTime
                    }
                    continue
                }
                items.append(IndexedItem(line: line, trimmed: trimmed, markerEnd: nil))
            }

            guard !items.isEmpty else { return [] }

            let hasV1 = items.contains { $0.trimmed.lowercased().hasPrefix("v1:") }
            let hasV2 = items.contains { $0.trimmed.lowercased().hasPrefix("v2:") }
            let hasV1V2Prefixes = hasV1 && hasV2

            var rows: [[String: Any]] = []
            var prevMainEnd: TimeInterval?

            for (idx, item) in items.enumerated() {
                let line = item.line
                let safeStart = max(0, line.startTime.isFinite ? line.startTime : 0)

                let isParenthesizedBacking = !parent.lyrics.isSyllable
                    && item.trimmed.hasPrefix("(")
                    && item.trimmed.hasSuffix(")")
                    && item.trimmed.count >= 3
                    && (prevMainEnd.map { safeStart < $0 + 1.5 } ?? false)
                let isBG = line.isBG || isParenthesizedBacking
                let isDuet = line.isDuet || (hasV1V2Prefixes && item.trimmed.lowercased().hasPrefix("v2:"))

                let nextStart: TimeInterval? = {
                    for j in (idx + 1)..<items.count {
                        let candidate = items[j]
                        if !isBG && candidate.line.isBG { continue }
                        let s = candidate.line.startTime
                        if s.isFinite && s >= safeStart { return s }
                    }
                    return nil
                }()

                let trackEnd = (parent.player.duration.isFinite && parent.player.duration > safeStart)
                    ? parent.player.duration
                    : (safeStart + 5.0)

                let rawEnd: TimeInterval
                if let markerEnd = item.markerEnd {
                    rawEnd = min(line.endTime ?? markerEnd, markerEnd)
                } else if !line.hasRealWordTimings {
                    let maxSingDur = max(3.2, min(10.0, Double(max(8, item.trimmed.count)) * 0.14 + 1.8))
                    if let nextStart {
                        if nextStart - safeStart > maxSingDur + 3.2 {
                            // Cap line hold so AMLL renders 3-dot InterludeDots during instrumental solos.
                            rawEnd = safeStart + maxSingDur
                        } else {
                            rawEnd = line.endTime ?? nextStart
                        }
                    } else {
                        rawEnd = min(line.endTime ?? trackEnd, safeStart + maxSingDur)
                    }
                } else {
                    rawEnd = line.endTime ?? line.words?.last?.endTime ?? nextStart ?? trackEnd
                }

                let safeEnd = max(safeStart + 0.08, rawEnd.isFinite ? rawEnd : (safeStart + 3.0))
                if !isBG {
                    prevMainEnd = safeEnd
                }

                var displayText = item.trimmed
                if hasV1V2Prefixes {
                    let lower = displayText.lowercased()
                    if lower.hasPrefix("v1:") || lower.hasPrefix("v2:") {
                        let stripped = String(displayText.dropFirst(3)).trimmingCharacters(in: .whitespaces)
                        if !stripped.isEmpty { displayText = stripped }
                    }
                }

                var words: [[String: Any]] = []
                if let matched = TypographyLyricsPolicy.matchedWords(for: line), !matched.isEmpty {
                    let parts = TypographyLyricsPolicy.segments(line.text)
                    for (part, word) in zip(parts, matched) {
                        let wStart = max(0, word.startTime.isFinite ? word.startTime : safeStart)
                        let wEnd = max(wStart + 0.02, word.endTime.isFinite ? word.endTime : safeEnd)
                        words.append([
                            "word": part,
                            "startTime": wStart * 1000,
                            "endTime": wEnd * 1000
                        ])
                    }
                }
                if words.isEmpty {
                    words = [[
                        "word": displayText,
                        "startTime": safeStart * 1000,
                        "endTime": safeEnd * 1000
                    ]]
                }

                rows.append([
                    "startTime": safeStart * 1000,
                    "endTime": safeEnd * 1000,
                    "words": words,
                    "translatedLyric": line.translatedText ?? "",
                    "romanLyric": line.romanText ?? "",
                    "isBG": isBG,
                    "isDuet": isDuet
                ])
            }

            return rows
        }
    }
}
