// Path: Tests/UnitTests/MixPlannerStage2Tests.swift

import MixModels
import MixPlanner
import Testing

@Suite("MixPlanner Stage 2")
struct MixPlannerStage2Tests {
    @Test("Off mode produces no transition")
    func off() {
        let plan = MixPlanner.plan(from: profile("a"), to: profile("b"),
                                   aMeta: meta("a"), bMeta: meta("b"),
                                   settings: MixSettings(mode: .off))
        #expect(plan.type == .none)
        #expect(plan.reason.isEmpty == false)
    }

    @Test("Crossfade uses cue points and normalization")
    func crossfade() {
        let plan = MixPlanner.plan(from: profile("a", lufs: -14),
                                   to: profile("b", lufs: -20),
                                   aMeta: meta("a"), bMeta: meta("b"),
                                   settings: MixSettings(mode: .crossfade, crossfadeSeconds: 6, loudnessNormalization: true))
        #expect(plan.type == .crossfade)
        #expect(plan.bars == 6)
        #expect(plan.aOutStartSec == 160)
        #expect(plan.bInStartSec == 8)
        #expect(plan.gainOffsetBdB == 6)
        #expect(plan.fx.count == 2)
    }

    @Test("Default playback does not change source loudness")
    func originalLevel() {
        let plan = MixPlanner.plan(from: profile("a", lufs: -14), to: profile("b", lufs: -8),
                                   aMeta: meta("a"), bMeta: meta("b"),
                                   settings: MixSettings(mode: .crossfade))
        #expect(plan.gainOffsetBdB == 0)
    }

    @Test("Gapless album and short tracks produce none")
    func exclusions() {
        let same = MixPlanner.plan(from: profile("a"), to: profile("b"),
                                   aMeta: meta("a", album: "x"), bMeta: meta("b", album: "x"),
                                   settings: MixSettings())
        #expect(same.type == .none)
        let short = MixPlanner.plan(from: profile("a", duration: 59), to: profile("b"),
                                    aMeta: meta("a", duration: 59), bMeta: meta("b"),
                                    settings: MixSettings(skipTransitionsWithinAlbum: false))
        #expect(short.type == .none)
    }

    @Test("Automix uses safe fade for a confirmed large key clash")
    func automixKeyClashFallsBack() {
        let plan = MixPlanner.plan(
            from: profile("a", bpm: 129.2, key: "6A"),
            to: profile("b", bpm: 120.19, key: "9A"),
            aMeta: meta("a"), bMeta: meta("b"),
            settings: MixSettings(mode: .automix, skipTransitionsWithinAlbum: false)
        )
        #expect(plan.type == .crossfade)
        #expect(plan.pitchShiftCentsB == 0)
        #expect(plan.reason.contains("Тональный конфликт"))
    }

    @Test("Automix accepts a one-semitone move to a neighboring Camelot key")
    func automixTruncatedTargetSearchRegression() {
        let plan = MixPlanner.plan(
            from: profile("a", bpm: 120, key: "6A"),
            to: profile("b", bpm: 120, key: "12A"),
            aMeta: meta("a"), bMeta: meta("b"),
            settings: MixSettings(mode: .automix, skipTransitionsWithinAlbum: false)
        )
        #expect(plan.type != .crossfade && plan.type != .none)
        #expect(abs(plan.pitchShiftCentsB) == 100)
        #expect(plan.reason.contains("Гармоническая подстройка"))
    }

    @Test("Short tracks still receive an automatic safe transition")
    func automixShortTrackUsesSafeFade() {
        let plan = MixPlanner.plan(
            from: profile("a", duration: 30), to: profile("b"),
            aMeta: meta("a", duration: 30), bMeta: meta("b"),
            settings: MixSettings(mode: .automix, skipTransitionsWithinAlbum: false)
        )
        #expect(plan.type == .crossfade)
        #expect(plan.rateA == 1 && plan.rateB == 1)
    }

    @Test("Duet plans vocal stack when tempo and Camelot lock")
    func duetQualityGatePass() {
        let a = profile("a", bpm: 124, key: "8A")
        let b = profile("b", bpm: 126, key: "8A")
        let plan = MixPlanner.plan(
            from: a, to: b,
            aMeta: meta("a"), bMeta: meta("b"),
            settings: MixSettings(mode: .duet, skipTransitionsWithinAlbum: false)
        )
        #expect(plan.type != .none)
        #expect(plan.reason.hasPrefix("DUET ·"))
        #expect(plan.tempoTargetBPM > 30)
        #expect(plan.bars >= 2)
        #expect(plan.fx.contains { $0.kind == .echoOut })
        #expect(plan.fx.contains { $0.kind == .highPass })
        #expect(!plan.fx.contains { $0.kind == .instrumentalize })
    }

    @Test("Duet stays dual-vocal soft plan when BPM cannot lock")
    func duetQualityGateSoft() {
        let a = profile("a", bpm: 90, key: "8A")
        let b = profile("b", bpm: 140, key: "8A")
        let plan = MixPlanner.plan(
            from: a, to: b,
            aMeta: meta("a"), bMeta: meta("b"),
            settings: MixSettings(mode: .duet, skipTransitionsWithinAlbum: false)
        )
        #expect(plan.reason.hasPrefix("DUET · soft"))
        #expect(!plan.fx.contains { $0.kind == .instrumentalize })
        #expect(plan.fx.contains { $0.kind == .echoOut })
    }

    @Test("Automix plans differ across harmonic / energy / key-clash pairs")
    func automixPlansVaryPerPair() {
        let settings = MixSettings(mode: .automix, skipTransitionsWithinAlbum: false)
        let match = MixPlanner.plan(
            from: profile("m1", bpm: 124, key: "8A", energy: 0.5),
            to: profile("m2", bpm: 126, key: "8A", energy: 0.55),
            aMeta: meta("m1"), bMeta: meta("m2"),
            settings: settings
        )
        let clash = MixPlanner.plan(
            from: profile("c1", bpm: 128, key: "11A", energy: 0.55),
            to: profile("c2", bpm: 129, key: "5A", energy: 0.55),
            aMeta: meta("c1"), bMeta: meta("c2"),
            settings: settings
        )
        let cliff = MixPlanner.plan(
            from: profile("t1", bpm: 122, key: "8A", energy: 0.8),
            to: profile("t2", bpm: 124, key: "8A", energy: 0.35),
            aMeta: meta("t1"), bMeta: meta("t2"),
            settings: settings
        )
        #expect(match.archetype != clash.archetype || abs(match.bars - clash.bars) > 0.5)
        #expect(match.reason != clash.reason)
        #expect(cliff.archetype == .spaceReverb)
        #expect(cliff.type == .beatmatchedShort && cliff.bars >= 8)
        #expect(!cliff.reason.contains("Tape Stop"))
        #expect(Set([match.archetype, clash.archetype, cliff.archetype]).count >= 2)
    }

    @Test("Mid-energy compatible pair plans Space Reverb wash with loop bars")
    func spaceReverbWash() {
        // Even mid energy, matched key/BPM, no drop, outro 18…35s (not long enough for seamlessLoop).
        let plan = MixPlanner.plan(
            from: profile("s1", bpm: 122, key: "8A", energy: 0.5, mixOut: 186, duration: 210),
            to: profile("s2", bpm: 124, key: "8A", energy: 0.52, mixOut: 186, duration: 210),
            aMeta: meta("s1", duration: 210), bMeta: meta("s2", duration: 210),
            settings: MixSettings(mode: .automix, skipTransitionsWithinAlbum: false)
        )
        #expect(plan.archetype == .spaceReverb)
        #expect(plan.fx.contains { $0.kind == .reverbWash })
        #expect(plan.fx.contains { $0.kind == .echoOut })
        #expect(plan.loopBarsA >= 2)
        #expect(plan.reason.contains("Space Reverb"))
    }

    @Test("Long compatible outro plans Seamless Loop with phrase loopBarsA and delay")
    func seamlessLoopBarsAndDelay() {
        let plan = MixPlanner.plan(
            from: profile("l1", bpm: 124, key: "8A", energy: 0.55, mixOut: 120, duration: 240),
            to: profile("l2", bpm: 126, key: "8A", energy: 0.58, mixOut: 120, duration: 240),
            aMeta: meta("l1", duration: 240), bMeta: meta("l2", duration: 240),
            settings: MixSettings(mode: .automix, skipTransitionsWithinAlbum: false)
        )
        #expect(plan.archetype == .seamlessLoop)
        #expect(plan.loopBarsA == 2 || plan.loopBarsA == 4)
        #expect(plan.fx.contains { $0.kind == .echoOut })
        #expect(plan.bars >= 16)
    }

    @Test("Automix routes beatmatched 2-semitone gap to Echo Freeze instead of crossfade")
    func automixTwoSemitoneGapUsesEchoFreeze() {
        let plan = MixPlanner.plan(
            from: profile("k1", bpm: 110, key: "4A"),
            to: profile("k2", bpm: 105.5, key: "6A"),
            aMeta: meta("k1"), bMeta: meta("k2"),
            settings: MixSettings(mode: .automix, skipTransitionsWithinAlbum: false)
        )
        #expect(plan.type == .filterEcho)
        #expect(plan.archetype == .echoFreeze)
        #expect(plan.pitchShiftCentsB == 0)
        #expect(abs(plan.rateA * 110 - plan.rateB * 105.5) < 0.05)
    }

    private func meta(_ id: String, album: String? = nil, duration: Double = 180) -> TrackMeta {
        TrackMeta(id: TrackID(raw: id), title: id, artist: "Test", albumID: album,
                  durationSec: duration, artworkURL: nil)
    }

    private func profile(
        _ id: String,
        duration: Double = 180,
        lufs: Float = -14,
        bpm: Float = 120,
        key: String? = nil,
        energy: Float = 0.5,
        mixOut: Double? = nil
    ) -> TrackProfile {
        let out = mixOut ?? max(8, duration - 20)
        TrackProfile(trackID: TrackID(raw: id), durationSec: duration,
                     sourceSampleRate: 44_100, sourceBitrateKbps: 320,
                     bpm: bpm, beatsSec: Array(stride(from: 0.0, to: duration, by: 0.5)),
                     downbeatsSec: Array(stride(from: 0.0, to: duration, by: 2)),
                     phraseStartsSec: Array(stride(from: 0.0, to: duration, by: 16)),
                     tempoStability: 1, camelotKey: key, integratedLUFS: lufs,
                     loudnessCurveLUFS: [], energyCurve: Array(repeating: energy, count: Int(duration)),
                     hasFadeOut: false, endsInSilence: false,
                     vocalPresence: Array(repeating: 0.55, count: Int(duration * 4)),
                     segments: [], mixInSec: 8, mixOutSec: out, mixable: true,
                     confidence: Confidence(bpm: 1, downbeats: 1, key: key == nil ? 0 : 1))
    }
}
