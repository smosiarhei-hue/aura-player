import SwiftUI
import WebKit

/// The local page only renders text. Transport and timing stay with Sonivo.
struct AMLLLyricsView: UIViewRepresentable {
    let lyrics: Lyrics
    let player: ActivePlayerPresentation
    @Binding var failed: Bool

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
        if let url = Bundle.main.url(forResource: "SonivoAMLL", withExtension: "html") {
            web.loadFileURL(url, allowingReadAccessTo: url)
        } else {
            Task { @MainActor in failed = true }
        }
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}

    static func dismantleUIView(_ web: WKWebView, coordinator: Coordinator) {
        coordinator.stopped = true
        coordinator.poll?.cancel()
        web.configuration.userContentController.removeScriptMessageHandler(forName: "sonivoLyrics")
        web.navigationDelegate = nil
        web.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let view: AMLLLyricsView
        var poll: Task<Void, Never>?
        var stopped = false
        init(_ view: AMLLLyricsView) { self.view = view }

        func fallback() {
            guard !stopped else { return }
            stopped = true
            poll?.cancel()
            view.failed = true
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fallback() }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fallback() }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fallback() }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard !stopped, message.frameInfo.isMainFrame else { return }
            if message.body as? String == "error" { fallback(); return }
            guard let i = message.body as? Int, view.lyrics.lines.indices.contains(i) else { return }
            view.player.seek(to: LyricsPlaybackClock.seekTime(lineStart: view.lyrics.lines[i].startTime))
        }

        func webView(_ web: WKWebView, didFinish navigation: WKNavigation!) {
            poll?.cancel()
            sync(web, first: true)
        }

        private func sync(_ web: WKWebView, first: Bool) {
            guard !stopped else { return }
            let player = view.player
            let time = LyricsPlaybackClock.time(for: player)
            var args: [String: Any] = ["ms": LyricsTimingStandard.position(time) * 1000,
                                      "active": player.isPlaying && !player.isBuffering]
            if first {
                guard let rows = makeRows() else { fallback(); return }
                args["rows"] = rows
                let size = SettingsStore.shared.lyricsFontSize
                args["size"] = size.isFinite ? min(60, max(30, size * 0.82)) : 38
            }
            // Structured arguments keep arbitrary lyric text out of executable code.
            let code = first ? "window.sonivoSync(rows,ms,active,size); return true;"
                             : "window.sonivoSync(null,ms,active,0); return true;"
            web.callAsyncJavaScript(code, arguments: args, in: nil, in: .page) { [weak self, weak web] result in
                guard let self, let web, !self.stopped else { return }
                if case .failure = result { self.fallback(); return }
                self.poll = Task { @MainActor [weak self, weak web] in
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled, let web else { return }
                    self?.sync(web, first: false)
                }
            }
        }

        private func makeRows() -> [[String: Any]]? {
            let lines = view.lyrics.lines
            var rows: [[String: Any]] = []
            for (i, line) in lines.enumerated() {
                let start = line.startTime
                let nextStart = i + 1 < lines.count ? lines[i + 1].startTime : nil
                let duration = view.player.duration
                let inferredEnd = nextStart ?? (duration.isFinite && duration > start
                    ? duration : start + 5)
                let end = line.endTime ?? inferredEnd
                guard start.isFinite, start >= 0, end.isFinite, end > start else { return nil }
                var words: [[String: Any]] = []
                if let matched = TypographyLyricsPolicy.matchedWords(for: line), !matched.isEmpty {
                    let parts = TypographyLyricsPolicy.segments(line.text)
                    for (part, word) in zip(parts, matched) {
                        guard word.startTime.isFinite, word.endTime.isFinite,
                              word.endTime > word.startTime else { return nil }
                        words.append(["word": part, "startTime": word.startTime * 1000, "endTime": word.endTime * 1000])
                    }
                } else {
                    words = [["word": line.text, "startTime": start * 1000, "endTime": end * 1000]]
                }
                rows.append(["startTime": start * 1000, "endTime": end * 1000, "words": words,
                             "translatedLyric": "", "romanLyric": "", "isBG": false, "isDuet": false])
            }
            return rows
        }
    }
}
