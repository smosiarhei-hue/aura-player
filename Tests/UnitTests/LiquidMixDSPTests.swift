import Foundation
import LiquidMix
@testable import Sonivo
import Testing

@Suite("LiquidMix DSP renderer and curves")
struct LiquidMixDSPTests {
    @Test("16-channel DSP renderer produces finite bounded stereo PCM")
    func renderWindowProducesFinitePCM() {
        let sr = LiquidMixTransitionRenderer.renderSampleRate
        let frames = sr * 12
        let stereoA = makeStereoSineInterleaved(frames: frames, freq: 220.0, sampleRate: sr)
        let stereoB = makeStereoSineInterleaved(frames: frames, freq: 330.0, sampleRate: sr)
        let monoA = stride(from: 0, to: stereoA.count, by: 2).map { stereoA[$0] }
        let monoB = stride(from: 0, to: stereoB.count, by: 2).map { stereoB[$0] }

        let winA = LiquidMixAudioWindow(sampleRate: sr, channels: 2, interleaved: stereoA, mono: monoA, windowStartSec: 170.0, totalDurationSec: 190.0)
        let winB = LiquidMixAudioWindow(sampleRate: sr, channels: 2, interleaved: stereoB, mono: monoB, windowStartSec: 0.0, totalDurationSec: 190.0)

        let analysis = LiquidMixAnalysisResult(
            durationSeconds: 190.0, rmsLevel: 0.2, tailEndRmsRatio: 0.8, lowEnergyRatio: 0.3,
            vocalPresenceScore: 0.4, estimatedBpm: 120.0, beatConfidence: 0.8, beatPhaseSeconds: 0.0,
            suggestedOutroStartSeconds: 170.0, suggestedEntrySeconds: 0.0
        )
        let styles: [LiquidMixTransitionStyle] = [
            .filterEchoSweep,
            .quickDropCut,
            .tapeStopDrop,
            .rhythmicBeatGate,
            .mashupReverseOverBeat,
            .mashupVocalOverBeat,
            .mashupStemBridge,
            .instrumentalLoopBridge
        ]
        for style in styles {
            let plan = LiquidMixTransitionPlan(
                shouldMix: true, style: style, mixTriggerOutSec: 170.0,
                preHoldSeconds: 1.0, blendDurationSeconds: 6.0, handoverFraction: 0.50,
                incomingEntrySec: 0.0, outgoingLoopTempoRatio: 1.0, incomingTempoRatio: 1.0,
                incomingGain: 1.0, isBeatMatched: true,
                useBeatLoop: style == .instrumentalLoopBridge,
                loopBeatsSeconds: style == .instrumentalLoopBridge ? 2.0 : 0.0,
                matchedBpm: 120.0, outgoingBpm: 120.0, incomingBpm: 120.0, harmonyScore: 0.8,
                phraseBars: 4, usedLiquidMix: false, neuralMixerCurves: nil, mixerPrediction: nil,
                vocalCueReason: "test", outAnalysis: analysis, inAnalysis: analysis, source: .baselineHeuristic
            )

            let pcm = LiquidMixTransitionRenderer.renderWindow(outgoing: winA, incoming: winB, plan: plan)
            #expect(!pcm.interleaved.isEmpty)
            #expect(pcm.interleaved.count % 2 == 0)
            #expect(pcm.interleaved.allSatisfy(\.isFinite))
            #expect(pcm.peakLevel > 0)
            #expect(pcm.peakLevel <= 1.02)
            #expect(!pcm.usedNeuralMixer)
            #expect(!pcm.usedKimVocalStems)
        }
    }

    @Test("quickDropCut delivers sub-bass drop anchor and low-end groove bed into calm incoming tracks")
    func quickDropCutPreservesPostDropBassAndWashBed() {
        let sr = LiquidMixTransitionRenderer.renderSampleRate
        let frames = sr * 10
        let stereoA = makeStereoSineInterleaved(frames: frames, freq: 65.0, sampleRate: sr)
        let stereoB = makeStereoSineInterleaved(frames: frames, freq: 380.0, sampleRate: sr)
        let monoA = stride(from: 0, to: stereoA.count, by: 2).map { stereoA[$0] }
        let monoB = stride(from: 0, to: stereoB.count, by: 2).map { stereoB[$0] }

        let winA = LiquidMixAudioWindow(sampleRate: sr, channels: 2, interleaved: stereoA, mono: monoA, windowStartSec: 170.0, totalDurationSec: 190.0)
        let winB = LiquidMixAudioWindow(sampleRate: sr, channels: 2, interleaved: stereoB, mono: monoB, windowStartSec: 0.0, totalDurationSec: 190.0)
        let analysis = LiquidMixAnalysisResult(
            durationSeconds: 190.0, rmsLevel: 0.2, tailEndRmsRatio: 0.8, lowEnergyRatio: 0.3,
            vocalPresenceScore: 0.4, estimatedBpm: 124.0, beatConfidence: 0.8, beatPhaseSeconds: 0.0,
            suggestedOutroStartSeconds: 170.0, suggestedEntrySeconds: 0.0
        )
        let plan = LiquidMixTransitionPlan(
            shouldMix: true, style: .quickDropCut, mixTriggerOutSec: 170.0,
            preHoldSeconds: 0.5, blendDurationSeconds: 6.5, handoverFraction: 0.50,
            incomingEntrySec: 0.0, outgoingLoopTempoRatio: 1.0, incomingTempoRatio: 1.0,
            incomingGain: 1.0, isBeatMatched: false, useBeatLoop: false, loopBeatsSeconds: 0.0,
            matchedBpm: 124.0, outgoingBpm: 124.0, incomingBpm: 124.0, harmonyScore: 0.6,
            phraseBars: 4, usedLiquidMix: false, neuralMixerCurves: nil, mixerPrediction: nil,
            vocalCueReason: "test", outAnalysis: analysis, inAnalysis: analysis, source: .baselineHeuristic
        )
        let pcm = LiquidMixTransitionRenderer.renderWindow(outgoing: winA, incoming: winB, plan: plan)
        let startPostDrop = Int(Double(pcm.sampleRate) * 3.8)
        let endPostDrop = min(pcm.interleaved.count / 2, Int(Double(pcm.sampleRate) * 5.0))
        var postSumSq = 0.0
        for f in startPostDrop..<endPostDrop {
            let s = Double(pcm.interleaved[f * 2])
            postSumSq += s * s
        }
        let postRms = sqrt(postSumSq / Double(max(1, endPostDrop - startPostDrop)))
        #expect(postRms > 0.04)
        #expect(pcm.interleaved.allSatisfy(\.isFinite))
    }

    @Test("CrossfadeCurve and AutoMixSafeCrossfade maintain unity sum and endpoints")
    func crossfadeCurvesBounds() {
        let eq0 = CrossfadeCurve.gains(progress: 0)
        let eq1 = CrossfadeCurve.gains(progress: 1)
        #expect(abs(eq0.outgoing - 1) < 0.001)
        #expect(abs(eq0.incoming) < 0.001)
        #expect(abs(eq1.outgoing) < 0.001)
        #expect(abs(eq1.incoming - 1) < 0.001)

        let safeHalf = AutoMixSafeCrossfade.gains(progress: 0.5)
        #expect(abs((safeHalf.outgoing + safeHalf.incoming) - 1.0) < 0.001)
    }

    private func makeStereoSineInterleaved(frames: Int, freq: Double, sampleRate: Int) -> [Float] {
        var out = [Float](repeating: 0, count: frames * 2)
        for i in 0..<frames {
            let s = 0.25 * Float(sin(2.0 * .pi * freq * Double(i) / Double(sampleRate)))
            out[i * 2] = s
            out[i * 2 + 1] = s
        }
        return out
    }
}
