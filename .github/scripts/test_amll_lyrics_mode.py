"""Regression guards and native macOS Swift tests for full AMLL Apple Music-like lyrics mode."""
from pathlib import Path
import platform
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class AMLLLyricsModeTests(unittest.TestCase):
    def test_build_script_pins_amll_packages_and_offline_csp(self):
        script = (ROOT / 'scripts/build-amll.sh').read_text(encoding='utf-8')
        for token in [
            '@applemusic-like-lyrics/core@0.7.2',
            '@applemusic-like-lyrics/lyric@1.1.0',
            'esbuild@0.25.12',
            '--external:@pixi/*',
            "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src data: blob:; font-src data:",
            'id="amll-bg"',
            'id="amll-scrim"',
            'id="amll-stage"',
            'Sonivo/Resources/SonivoAMLL.html',
        ]:
            self.assertIn(token, script)

    def test_amll_js_wires_lyric_player_mesh_background_ttml_and_gestures(self):
        js = (ROOT / 'scripts/amll.js').read_text(encoding='utf-8')
        for token in [
            'LyricPlayer',
            'BackgroundRender',
            'MeshGradientRenderer',
            'parseTTML',
            'BackgroundRender.new(MeshGradientRenderer)',
            'player.setEnableBlur(true)',
            'player.setEnableScale(true)',
            'player.setEnableSpring(true)',
            'player.setWordFadeWidth(0.5)',
            'player.getBottomLineElement',
            'const img = new Image()',
            'bg.setAlbum(img)',
            'bg.setLowFreqVolume(',
            "player.addEventListener('line-click'",
            'startMs / 1000',
            "type: 'tapEmpty'",
            "type: 'scroll'",
            'player.setCurrentTime(ms, true)',
        ]:
            self.assertIn(token, js)

    def test_swift_bridge_updates_state_supports_interludes_and_never_mutates_audio(self):
        bridge = (ROOT / 'Sonivo/AMLLLyricsView.swift').read_text(encoding='utf-8')
        for token in [
            'context.coordinator.parent = self',
            'pushImmediateIfReady(web)',
            'maxSingDur',
            'case "seek":',
            'case "tapEmpty":',
            'case "scroll":',
            'case "error":',
            'LyricsPlaybackClock.seekTime(',
            'LyricsPlaybackClock.time(for: player)',
            'UIGraphicsImageRenderer(',
            'data:image/jpeg;base64,',
            'window.sonivoSync(payload); return true;',
        ]:
            self.assertIn(token, bridge)
        for forbidden in ['AVAudioSession', 'player.play(', 'player.resume()', 'URLSession']:
            self.assertNotIn(forbidden, bridge)

    def test_player_and_lyrics_sheet_wire_amll_without_stealing_taps(self):
        player = (ROOT / 'Sonivo/PlayerScreenV2.swift').read_text(encoding='utf-8')
        lyrics_layout = player.split('ZStack(alignment: .bottomTrailing) {', 1)[1].split(
            'VocalIsolationControlView()', 1
        )[0]
        self.assertNotIn('.onTapGesture', lyrics_layout)
        inline_stage = player.split('private func inlineLyricsStage', 1)[1].split(
            'private var closeLyricsButton', 1
        )[0]
        for token in [
            'AMLLLyricsView(',
            'artworkImage:',
            'bassEnergy: bassEnergy',
            'showsMeshBackground: false',
            'onTapEmpty: { revealLyricsControls() }',
            'onUserScroll:',
        ]:
            self.assertIn(token, inline_stage)
        self.assertIn('.blur(radius: 36)', player)
        self.assertIn('.fill(.regularMaterial)', player)

        sheet = (ROOT / 'Sonivo/lyricsview.swift').read_text(encoding='utf-8')
        for token in [
            'AMLLLyricsView(',
            'showsMeshBackground: false',
            '.blur(radius: 36)',
            'TypographyLyricsView(lyrics: lyrics, player: player,',
            'Изменить текст',
        ]:
            self.assertIn(token, sheet)

        client = (ROOT / 'Sonivo/AMLLTTMLClient.swift').read_text(encoding='utf-8')
        for token in [
            'LyricsMatchPolicy.matches(',
            'LyricsMatchPolicy.durationMatches(',
            'Steve-xmh/amll-ttml-db',
            'TTMLParser.parse(',
            'private nonisolated struct ITunesSearchResponse: Decodable, Sendable',
            'private nonisolated struct ITunesTrack: Decodable, Sendable',
        ]:
            self.assertIn(token, client)

    @unittest.skipUnless(
        platform.system() == 'Darwin' and shutil.which('swiftc'),
        'Runs native TTML Swift fixture on macOS',
    )
    def test_actual_swift_ttml_parser_and_overlapping_backing_vocal_validation(self):
        fixture = r'''
import Foundation

@MainActor final class ActivePlayerPresentation {
    var lyricsPresentationPosition: Double = 0
}

@main struct Checks {
    static func main() {
        let sampleTTML = """
        <tt xmlns="http://www.w3.org/ns/ttml" xmlns:ttm="http://www.w3.org/ns/ttml#metadata">
          <body>
            <div>
              <p begin="00:10.000" end="00:14.000" ttm:agent="v1">
                <span begin="00:10.000" end="00:11.000">Hello </span>
                <span begin="00:11.000" end="00:12.500">bright </span>
                <span begin="00:12.500" end="00:14.000">world</span>
                <span ttm:role="x-bg" begin="00:12.000" end="00:14.500">
                  <span begin="00:12.000" end="00:13.200">(oh </span>
                  <span begin="00:13.200" end="00:14.500">yeah)</span>
                </span>
                <span ttm:role="x-translation">Привет яркий мир</span>
                <span ttm:role="x-roman">Privet yarkiy mir</span>
              </p>
              <p begin="00:15.000" end="00:18.000" ttm:agent="v2">
                <span begin="00:15.000" end="00:16.500">Second </span>
                <span begin="00:16.500" end="00:18.000">voice</span>
              </p>
            </div>
          </body>
        </tt>
        """
        let parsed = TTMLParser.parse(sampleTTML, title: "Test", artist: "Artist", sourceName: "AMLL TTML")
        precondition(parsed.isSynchronized, "Parsed TTML must be synchronized")
        precondition(parsed.hasDynamicWordTimings, "Parsed TTML must have syllable/word timings")
        precondition(parsed.rawTTML != nil && parsed.rawTTML!.contains("<tt"), "rawTTML must be preserved")
        precondition(parsed.lines.count == 3, "Expected main, overlapping BG, and duet line")

        let validated = LyricsMatchPolicy.validatedTimings(parsed, duration: 120)
        precondition(validated.isSynchronized, "Validated TTML must stay synchronized")
        precondition(validated.hasDynamicWordTimings, "Overlapping BG vocal must not wipe main-line word timings")
        precondition(validated.rawTTML == parsed.rawTTML, "validatedTimings must preserve rawTTML")

        let main = validated.lines[0]
        precondition(!main.isBG && !main.isDuet)
        precondition(main.words?.count == 3, "Main line must keep all 3 words despite overlapping BG at 12s")
        precondition(main.translatedText == "Привет яркий мир")
        precondition(main.romanText == "Privet yarkiy mir")

        let bg = validated.lines[1]
        precondition(bg.isBG && !bg.isDuet)
        precondition(bg.words?.count == 2)

        let duet = validated.lines[2]
        precondition(!duet.isBG && duet.isDuet)
        precondition(duet.words?.count == 2)

        print("AMLL TTMLParser and overlapping backing-vocal validation passed")
    }
}
'''
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)
            (p / 'Checks.swift').write_text(fixture, encoding='utf-8')
            cmd = [
                'swiftc', '-swift-version', '6', '-parse-as-library',
                str(ROOT / 'Sonivo/lyricsmodel.swift'),
                str(ROOT / 'Sonivo/TypographyLyricsPolicy.swift'),
                str(ROOT / 'Sonivo/LyricsMatchPolicy.swift'),
                str(p / 'Checks.swift'),
                '-o', str(p / 'checks'),
            ]
            build = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
            self.assertEqual(build.returncode, 0, build.stderr[-10000:])
            run = subprocess.run([str(p / 'checks')], capture_output=True, text=True, timeout=30)
            self.assertEqual(run.returncode, 0, (run.stdout + run.stderr)[-10000:])


if __name__ == '__main__':
    unittest.main()
