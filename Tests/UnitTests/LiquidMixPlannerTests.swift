import Foundation
import LiquidMix
import Testing

@Suite("LiquidMix planning and alignment")
struct LiquidMixPlannerTests {
    @Test("DJ BPM normalization folds half-time and double-time into playable range")
    func normalizeDjBpm() {
        #expect(abs(LiquidMixAnalyzer.normalizeDjBpm(62.0) - 124.0) < 0.01)
        #expect(abs(LiquidMixAnalyzer.normalizeDjBpm(190.0) - 95.0) < 0.01)
        #expect(abs(LiquidMixAnalyzer.normalizeDjBpm(128.0) - 128.0) < 0.01)
        #expect(LiquidMixAnalyzer.normalizeDjBpm(0.0) == 0.0)
    }

    @Test("Camelot wheel compatibility checks adjacent and relative keys")
    func camelotCompatibility() {
        #expect(LiquidMixBeatTracker.isHarmonicallyCompatible("8A", "8A"))
        #expect(LiquidMixBeatTracker.isHarmonicallyCompatible("8A", "8B"))
        #expect(LiquidMixBeatTracker.isHarmonicallyCompatible("8A", "9A"))
        #expect(LiquidMixBeatTracker.isHarmonicallyCompatible("12A", "1A"))
        #expect(!LiquidMixBeatTracker.isHarmonicallyCompatible("8A", "3A"))
    }

    @Test("Baseline planner chooses dynamic phrase bars and beatmatched tempo ratio")
    func dynamicPlannerAndAlignment() {
        let outBeats = (0..<96).map { 150.0 + Double($0) * (60.0 / 126.0) }
        let outDownbeats = stride(from: 0, to: outBeats.count, by: 4).map { outBeats[$0] }
        let inBeats = (0..<96).map { Double($0) * (60.0 / 124.0) }
        let inDownbeats = stride(from: 0, to: inBeats.count, by: 4).map { inBeats[$0] }

        let outgoing = LiquidMixAnalysisResult(
            durationSeconds: 200.0,
            rmsLevel: 0.18,
            tailEndRmsRatio: 0.72,
            lowEnergyRatio: 0.35,
            vocalPresenceScore: 0.30,
            estimatedBpm: 126.0,
            beatConfidence: 0.85,
            beatPhaseSeconds: outDownbeats[0],
            suggestedOutroStartSeconds: 176.0,
            suggestedEntrySeconds: 0.0,
            beats: outBeats,
            downbeats: outDownbeats,
            camelotKey: "8A",
            keyConfidence: 0.8
        )
        let incoming = LiquidMixAnalysisResult(
            durationSeconds: 210.0,
            rmsLevel: 0.17,
            tailEndRmsRatio: 0.80,
            lowEnergyRatio: 0.40,
            vocalPresenceScore: 0.45,
            estimatedBpm: 124.0,
            beatConfidence: 0.85,
            beatPhaseSeconds: inDownbeats[0],
            suggestedOutroStartSeconds: 185.0,
            suggestedEntrySeconds: 4.0,
            beats: inBeats,
            downbeats: inDownbeats,
            camelotKey: "9A",
            keyConfidence: 0.8
        )

        let plan = LiquidMixAnalyzer.planTransition(mode: .automix, outgoing: outgoing, incoming: incoming)
        #expect(plan.shouldMix)
        #expect(plan.isBeatMatched)
        #expect([2, 4, 8, 16].contains(plan.phraseBars))
        #expect(plan.mixTriggerOutSec < outgoing.durationSeconds)
        #expect(plan.blendDurationSeconds >= 3.0)

        let aligned = LiquidMixAnalyzer.alignPlanForActualTrigger(
            plan,
            outgoing: outgoing,
            incoming: incoming,
            actualTriggerOutSec: plan.mixTriggerOutSec + 0.3
        )
        #expect(aligned.shouldMix)
        #expect(aligned.incomingEntrySec >= 0.0)
        #expect(aligned.blendDurationSeconds >= 3.0)

        let rotated = LiquidMixAnalyzer.planTransition(
            mode: .automix,
            outgoing: outgoing,
            incoming: incoming,
            recentStyles: [plan.style]
        )
        #expect(rotated.shouldMix)
        #expect(rotated.style != plan.style)
    }

    @Test("Synced lyric cue extractor finds first sung timestamp and gaps")
    func lyricCueExtraction() {
        let lines: [(startSec: Double, endSec: Double?, text: String)] = [
            (12.0, 15.0, "Verse line"),
            (19.0, 22.0, "[Chorus] Hook"),
            (168.0, 171.0, "Outro repeat")
        ]
        let cues = LiquidMixAnalyzer.extractLyricCues(lines: lines, isSynchronized: true, trackDurationSec: 200.0)
        #expect(cues.hasSyncedLyrics)
        #expect(cues.firstSungSeconds == 12.0)
        #expect(cues.firstHookStartSeconds == 19.0)
        #expect(!cues.vocalGaps.isEmpty)
        #expect(cues.outroInstrumentalSeconds > 20.0)
    }
}
