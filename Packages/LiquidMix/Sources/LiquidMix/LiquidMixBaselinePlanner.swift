import Foundation

public enum LiquidMixAnalyzer {
    public static let minBpm = 72.0
    public static let maxBpm = 168.0
    public static let minAnalysisBpm = 42.0

    public static func normalizeDjBpm(_ bpm: Double) -> Double {
        guard bpm >= minAnalysisBpm, bpm.isFinite else { return 0.0 }
        var v = bpm
        while v < minBpm { v *= 2.0 }
        while v > maxBpm { v *= 0.5 }
        return v
    }

    public static func computePreHoldSourceAdvance(_ preHoldWallSec: Double, outTempoRatio: Float) -> Double {
        preHoldWallSec <= 0.0 ? 0.0 : preHoldWallSec * (1.0 + 0.54 * (Double(outTempoRatio) - 1.0))
    }

    // MARK: - Track Tail / Head Analysis (LiquidMixNet v4 + BeatThis! + Goertzel Key)

    public static func analyzeOutgoingTail(
        monoSamples: [Float],
        sampleRate: Int,
        windowStartSeconds: Double,
        totalDurationSeconds: Double,
        explicitEncoderURL: URL? = nil,
        explicitBeatURL: URL? = nil
    ) async -> LiquidMixAnalysisResult {
        async let profileTask = LiquidMixEncoderEngine.shared.analyze(
            mono: monoSamples,
            sampleRate: sampleRate,
            offsetSeconds: windowStartSeconds,
            explicitEncoderURL: explicitEncoderURL
        )
        async let beatTask = LiquidMixBeatTracker.shared.trackBeats(
            monoSamples: monoSamples,
            sampleRate: sampleRate,
            offsetSeconds: windowStartSeconds,
            explicitModelURL: explicitBeatURL
        )

        let profile = await profileTask
        let beatGrid = await beatTask ?? LiquidMixBeatTracker.dspRhythmFallback(
            monoSamples: monoSamples,
            sampleRate: sampleRate,
            offsetSeconds: windowStartSeconds
        )

        let rms = computeRms(monoSamples)
        let tailSliceCount = min(monoSamples.count, sampleRate * 5)
        let tailRms = tailSliceCount > 0 ? computeRms(Array(monoSamples.suffix(tailSliceCount))) : rms
        let tailRatio = rms > 1e-6 ? tailRms / rms : 0.75

        let contentEnd = detectContentEndSeconds(mono: monoSamples, sampleRate: sampleRate, windowStartSec: windowStartSeconds, totalDurationSec: totalDurationSeconds)
        let (goertzelKey, goertzelConf) = LiquidMixBeatTracker.estimateCamelotKey(monoSamples: monoSamples, sampleRate: sampleRate)

        let (effKey, effKeyConf) = resolveCamelotKey(
            dspKey: goertzelKey,
            dspConfidence: Double(goertzelConf),
            neuralKey: profile?.camelotKey,
            neuralConfidence: profile?.keyProb ?? 0.0
        )

        let vocalScore: Double
        let lowEnergyRatio: Double
        if let profile {
            vocalScore = Double(meanSeqColumn(profile.seqOut, col: 128, from: LiquidMixTrackProfile.steps - 24, to: LiquidMixTrackProfile.steps))
            lowEnergyRatio = Double(meanSeqColumn(profile.seqOut, col: 130, from: LiquidMixTrackProfile.steps - 16, to: LiquidMixTrackProfile.steps))
        } else {
            vocalScore = 0.45
            lowEnergyRatio = 0.30
        }

        let estBpm: Double
        let beatConf: Double
        let beats: [Double]
        let downbeats: [Double]
        let hasNeuralBeatGrid = (profile?.bpm ?? 0) > 0 && !(profile?.beatTimes.isEmpty ?? true)
        if hasNeuralBeatGrid, let profile {
            estBpm = normalizeDjBpm(profile.bpm)
            beatConf = beatGrid.map { bg in
                let gap = min(abs(1.0 - estBpm / max(1.0, bg.bpm)),
                              min(abs(1.0 - estBpm / max(1.0, bg.bpm * 2.0)),
                                  abs(1.0 - estBpm / max(1.0, bg.bpm * 0.5))))
                return gap <= 0.06 ? max(0.76, bg.confidence) : 0.72
            } ?? 0.72
            beats = profile.beatTimes
            downbeats = profile.downbeatTimes
        } else if let beatGrid, beatGrid.bpm > 0 {
            estBpm = normalizeDjBpm(beatGrid.bpm)
            beatConf = beatGrid.confidence
            beats = beatGrid.beats
            downbeats = beatGrid.downbeats
        } else {
            estBpm = 0
            beatConf = 0
            beats = []
            downbeats = []
        }

        let phase = downbeats.first ?? beats.first ?? windowStartSeconds
        let suggestedOutro = max(totalDurationSeconds * 0.55, min(contentEnd - 12.0, totalDurationSeconds - 14.0))

        return LiquidMixAnalysisResult(
            durationSeconds: totalDurationSeconds,
            rmsLevel: max(rms, 0.02),
            tailEndRmsRatio: tailRatio,
            lowEnergyRatio: lowEnergyRatio,
            vocalPresenceScore: vocalScore,
            estimatedBpm: estBpm,
            beatConfidence: beatConf,
            beatPhaseSeconds: phase,
            suggestedOutroStartSeconds: max(0.0, suggestedOutro),
            suggestedEntrySeconds: 0.0,
            usedFallback: (profile == nil && beatGrid == nil),
            reason: profile != nil ? "liquidmix_v4_encoder" : (beatGrid != nil ? "beat_grid_fallback" : "energy_fallback"),
            beats: beats,
            downbeats: downbeats,
            firstAudibleSeconds: 0.0,
            contentEndSeconds: contentEnd,
            firstVocalSeconds: -1.0,
            analyzerBackend: profile != nil ? "liquidmix_v4" : (beatGrid != nil ? "beat_this_or_dsp" : "energy"),
            repeatingVocalOutroSeconds: 0.0,
            camelotKey: effKey,
            keyConfidence: effKeyConf,
            liquidMix: profile
        )
    }

    public static func analyzeIncomingHead(
        monoSamples: [Float],
        sampleRate: Int,
        windowStartSeconds: Double = 0.0,
        totalDurationSeconds: Double,
        explicitEncoderURL: URL? = nil,
        explicitBeatURL: URL? = nil
    ) async -> LiquidMixAnalysisResult {
        async let profileTask = LiquidMixEncoderEngine.shared.analyze(
            mono: monoSamples,
            sampleRate: sampleRate,
            offsetSeconds: windowStartSeconds,
            explicitEncoderURL: explicitEncoderURL
        )
        async let beatTask = LiquidMixBeatTracker.shared.trackBeats(
            monoSamples: monoSamples,
            sampleRate: sampleRate,
            offsetSeconds: windowStartSeconds,
            explicitModelURL: explicitBeatURL
        )

        let profile = await profileTask
        let beatGrid = await beatTask ?? LiquidMixBeatTracker.dspRhythmFallback(
            monoSamples: monoSamples,
            sampleRate: sampleRate,
            offsetSeconds: windowStartSeconds
        )

        let rms = computeRms(monoSamples)
        let firstAudible = detectFirstAudibleSeconds(mono: monoSamples, sampleRate: sampleRate, windowStartSec: windowStartSeconds)
        let (goertzelKey, goertzelConf) = LiquidMixBeatTracker.estimateCamelotKey(monoSamples: monoSamples, sampleRate: sampleRate)

        let (effKey, effKeyConf) = resolveCamelotKey(
            dspKey: goertzelKey,
            dspConfidence: Double(goertzelConf),
            neuralKey: profile?.camelotKey,
            neuralConfidence: profile?.keyProb ?? 0.0
        )

        var firstVocalSec = -1.0
        var vocalScore = 0.45
        if let profile {
            vocalScore = Double(meanSeqColumn(profile.seqIn, col: 128, from: 0, to: 24))
            for k in 0..<min(profile.validBeats, LiquidMixTrackProfile.steps) {
                if profile.seqIn[k * LiquidMixTrackProfile.inDim + 150] <= 0.5 || profile.inStepTimes[k].isNaN { continue }
                if profile.seqIn[k * LiquidMixTrackProfile.inDim + 128] > 0.30 {
                    firstVocalSec = profile.inStepTimes[k]
                    break
                }
            }
        }

        let estBpm: Double
        let beatConf: Double
        let beats: [Double]
        let downbeats: [Double]
        let hasNeuralBeatGrid = (profile?.bpm ?? 0) > 0 && !(profile?.beatTimes.isEmpty ?? true)
        if hasNeuralBeatGrid, let profile {
            estBpm = normalizeDjBpm(profile.bpm)
            beatConf = beatGrid.map { bg in
                let gap = min(abs(1.0 - estBpm / max(1.0, bg.bpm)),
                              min(abs(1.0 - estBpm / max(1.0, bg.bpm * 2.0)),
                                  abs(1.0 - estBpm / max(1.0, bg.bpm * 0.5))))
                return gap <= 0.06 ? max(0.76, bg.confidence) : 0.72
            } ?? 0.72
            beats = profile.beatTimes
            downbeats = profile.downbeatTimes
        } else if let beatGrid, beatGrid.bpm > 0 {
            estBpm = normalizeDjBpm(beatGrid.bpm)
            beatConf = beatGrid.confidence
            beats = beatGrid.beats
            downbeats = beatGrid.downbeats
        } else {
            estBpm = 0
            beatConf = 0
            beats = []
            downbeats = []
        }

        let phase = downbeats.first ?? beats.first ?? firstAudible
        let suggestedEntry = firstAudible > 1.5 ? min(firstAudible, 12.0) : 0.0

        return LiquidMixAnalysisResult(
            durationSeconds: totalDurationSeconds,
            rmsLevel: max(rms, 0.02),
            tailEndRmsRatio: 1.0,
            lowEnergyRatio: 0.30,
            vocalPresenceScore: vocalScore,
            estimatedBpm: estBpm,
            beatConfidence: beatConf,
            beatPhaseSeconds: phase,
            suggestedOutroStartSeconds: 0.0,
            suggestedEntrySeconds: suggestedEntry,
            usedFallback: (profile == nil && beatGrid == nil),
            reason: profile != nil ? "liquidmix_v4_encoder" : (beatGrid != nil ? "beat_grid_fallback" : "energy_fallback"),
            beats: beats,
            downbeats: downbeats,
            firstAudibleSeconds: firstAudible,
            contentEndSeconds: totalDurationSeconds,
            firstVocalSeconds: firstVocalSec,
            analyzerBackend: profile != nil ? "liquidmix_v4" : (beatGrid != nil ? "beat_this_or_dsp" : "energy"),
            repeatingVocalOutroSeconds: 0.0,
            camelotKey: effKey,
            keyConfidence: effKeyConf,
            liquidMix: profile
        )
    }

    private static func resolveCamelotKey(
        dspKey: String?,
        dspConfidence: Double,
        neuralKey: String?,
        neuralConfidence: Double
    ) -> (String?, Double) {
        let hasNeural = neuralKey.map { !$0.isEmpty } ?? false
        let hasDsp = dspKey.map { !$0.isEmpty } ?? false
        if !hasNeural { return (dspKey, dspConfidence) }
        if !hasDsp { return (neuralKey, neuralConfidence) }
        if dspKey?.caseInsensitiveCompare(neuralKey ?? "") == .orderedSame {
            return (dspKey, max(dspConfidence, neuralConfidence))
        }
        // Never attach the loser's confidence score to the winning key guess.
        return neuralConfidence > dspConfidence
            ? (neuralKey, neuralConfidence * 0.80)
            : (dspKey, dspConfidence * 0.80)
    }

    // MARK: - Baseline Transition Planner & Trigger Alignment

    public static func planTransition(
        mode: LiquidMixMode,
        outgoing: LiquidMixAnalysisResult,
        incoming: LiquidMixAnalysisResult,
        allowBeatMatch: Bool = true,
        recentStyles: [LiquidMixTransitionStyle]? = nil,
        outLyrics: LiquidMixLyricCues? = nil,
        inLyrics: LiquidMixLyricCues? = nil
    ) -> LiquidMixTransitionPlan {
        if mode == .off || mode == .gapless {
            return makeDisabledPlan(outgoing: outgoing, incoming: incoming, reason: "mode_\(mode.rawValue)")
        }
        guard outgoing.durationSeconds >= 10.0, incoming.durationSeconds >= 8.0 else {
            return makeDisabledPlan(outgoing: outgoing, incoming: incoming, reason: "track_too_short")
        }

        let loudnessGain = Float(min(max(outgoing.rmsLevel / max(0.015, incoming.rmsLevel), 0.62), 1.60))

        if mode == .crossfade {
            let entry = min(max(incoming.suggestedEntrySeconds, 0.0), min(2.0, max(0.0, incoming.durationSeconds - 1.0)))
            let requestedFade = min(max(min(outgoing.durationSeconds, incoming.durationSeconds) * 0.24, 8.5), 13.0)
            let availableOut = max(0.0, outgoing.durationSeconds - 1.50)
            let availableIn = max(0.0, incoming.durationSeconds - entry - 0.50)
            let fadeDur = max(0.5, min(requestedFade, min(availableOut, availableIn)))
            let trigger = max(1.0, outgoing.durationSeconds - fadeDur - 0.50)
            return LiquidMixTransitionPlan(
                shouldMix: true,
                style: .atmosphericEchoFade,
                mixTriggerOutSec: trigger,
                preHoldSeconds: 0.0,
                blendDurationSeconds: fadeDur,
                handoverFraction: 0.50,
                incomingEntrySec: entry,
                outgoingLoopTempoRatio: 1.0,
                incomingTempoRatio: 1.0,
                incomingGain: loudnessGain,
                isBeatMatched: false,
                useBeatLoop: false,
                loopBeatsSeconds: 0.0,
                matchedBpm: 0.0,
                outgoingBpm: normalizeDjBpm(outgoing.estimatedBpm),
                incomingBpm: normalizeDjBpm(incoming.estimatedBpm),
                harmonyScore: 0.5,
                phraseBars: 4,
                usedLiquidMix: false,
                neuralMixerCurves: nil,
                mixerPrediction: nil,
                vocalCueReason: "crossfade_mode",
                outAnalysis: outgoing,
                inAnalysis: incoming,
                source: .crossfadeFallback
            )
        }

        var isBeatMatched = false
        var outLoopRate: Float = 1.0
        var inTempoRate: Float = 1.0
        var matchedBpm = 0.0
        var bpmGapPct = 100.0

        let outNormBpm = normalizeDjBpm(outgoing.estimatedBpm)
        let inNormBpm = normalizeDjBpm(incoming.estimatedBpm)

        if allowBeatMatch,
           outgoing.beatConfidence >= 0.14,
           incoming.beatConfidence >= 0.14,
           outNormBpm >= minBpm,
           inNormBpm >= minBpm {
            var bestCandidate = inNormBpm
            var bestMult = 1.0
            var bestDiff = Double.greatestFiniteMagnitude
            for mult in [1.0, 2.0, 0.5] {
                let cand = inNormBpm * mult
                let ratio = outNormBpm / cand
                let diff = abs(1.0 - ratio)
                if diff < bestDiff {
                    bestDiff = diff
                    bestCandidate = cand
                    bestMult = mult
                }
            }
            let rawRatio = outNormBpm / bestCandidate
            bpmGapPct = abs(1.0 - rawRatio) * 100.0
            let masterTempoEligible = abs(bestMult - 1.0) < 0.01 && outgoing.beatConfidence >= 0.25 && incoming.beatConfidence >= 0.25
            if (rawRatio >= 0.89 && rawRatio <= 1.11) || (masterTempoEligible && rawRatio >= 0.80 && rawRatio <= 1.25) {
                isBeatMatched = true
                let bridgeBpm = sqrt(outNormBpm * bestCandidate)
                if rawRatio >= 0.96 && rawRatio <= 1.04 {
                    outLoopRate = abs(1.0 - rawRatio) > 0.010
                        ? Float(min(max(bridgeBpm / outNormBpm, 0.96), 1.04))
                        : 1.0
                    inTempoRate = outLoopRate == 1.0
                        ? Float(rawRatio)
                        : Float(min(max(bridgeBpm / bestCandidate, 0.96), 1.04))
                    matchedBpm = outLoopRate == 1.0 ? outNormBpm : bridgeBpm
                } else {
                    outLoopRate = Float(min(max(bridgeBpm / outNormBpm, 0.885), 1.125))
                    inTempoRate = Float(min(max(bridgeBpm / bestCandidate, 0.885), 1.125))
                    matchedBpm = bridgeBpm
                }
            }
        }

        let isFullLength = outgoing.durationSeconds >= 70.0 && incoming.durationSeconds >= 50.0
        let hasSyncedLyricRepeat = outLyrics?.hasRepeatedOutroPhrase == true && (outLyrics?.repeatedOutroStartSeconds ?? 0) > 0.0
        let outHasRepeatedWords = hasSyncedLyricRepeat ||
            (outgoing.repeatingVocalOutroSeconds > outgoing.durationSeconds * 0.45 &&
             outgoing.durationSeconds - outgoing.repeatingVocalOutroSeconds >= 10.0)
        let repeatedAnchorSec = hasSyncedLyricRepeat
            ? (outLyrics?.repeatedOutroStartSeconds ?? 0.0)
            : outgoing.repeatingVocalOutroSeconds

        let harmonicallyCompatible = LiquidMixBeatTracker.isHarmonicallyCompatible(outgoing.camelotKey, incoming.camelotKey)
        let outHasLyricOutro = outLyrics?.hasSyncedLyrics == true && (outLyrics?.outroInstrumentalSeconds ?? 0) >= 7.5
        let outSingsLate = outLyrics?.hasSyncedLyrics == true && (outLyrics?.outroInstrumentalSeconds ?? 0) < 4.5
        let outHasVocalsAtEnd = outHasRepeatedWords || outSingsLate || (!outHasLyricOutro && outgoing.vocalPresenceScore >= 0.54)
        let outEndsAbruptlyHot = outgoing.tailEndRmsRatio >= 0.85

        let outIsInstrumentalTail = !outHasVocalsAtEnd && (outHasLyricOutro || outgoing.vocalPresenceScore < 0.34)
        let inHasVocals = (inLyrics?.hasSyncedLyrics == true && (inLyrics?.firstSungSeconds ?? -1.0) >= 0.0)
            || incoming.vocalPresenceScore >= 0.36
        let strongKeyClash = !harmonicallyCompatible && outgoing.keyConfidence >= 0.28 && incoming.keyConfidence >= 0.28

        let recent = recentStyles ?? []
        let lastStyle = recent.last ?? .auto
        var style: LiquidMixTransitionStyle
        var blendDur: Double
        var reason: String
        let preHold = 0.0

        if !isBeatMatched {
            if hasSyncedLyricRepeat || (outHasVocalsAtEnd && isFullLength) {
                if lastStyle == .vocalSafeCut {
                    style = .tapeStopDrop
                    blendDur = isFullLength ? 7.0 : 5.0
                } else if lastStyle == .tapeStopDrop {
                    style = incoming.beatConfidence >= 0.24 ? .quickDropCut : .filterEchoSweep
                    blendDur = style == .quickDropCut ? (isFullLength ? 6.8 : 4.8) : (isFullLength ? 7.5 : 5.5)
                } else if lastStyle == .quickDropCut {
                    style = .filterEchoSweep
                    blendDur = isFullLength ? 7.5 : 5.5
                } else {
                    style = .vocalSafeCut
                    blendDur = isFullLength ? 6.5 : 4.5
                }
                reason = "baseline_\(style.displayName)_gap_\(Int(round(bpmGapPct)))%"
            } else if outEndsAbruptlyHot && incoming.suggestedEntrySeconds < 1.5 && incoming.beatConfidence >= 0.20 {
                if lastStyle == .tapeStopDrop {
                    style = incoming.beatConfidence >= 0.24 ? .quickDropCut : .filterEchoSweep
                } else if lastStyle == .quickDropCut {
                    style = .filterEchoSweep
                } else {
                    style = .tapeStopDrop
                }
                blendDur = style == .quickDropCut ? (isFullLength ? 6.8 : 4.8) : (isFullLength ? 7.2 : 5.2)
                reason = "baseline_hot_\(style.displayName)"
            } else {
                style = lastStyle == .atmosphericEchoFade ? .filterEchoSweep : .atmosphericEchoFade
                blendDur = isFullLength ? 9.0 : 6.0
                reason = "baseline_\(style.displayName)"
            }
        } else {
            let beatPeriod = matchedBpm > 30 ? (60.0 / matchedBpm) : (60.0 / max(minBpm, outNormBpm))
            if strongKeyClash && !hasSyncedLyricRepeat {
                style = lastStyle == .filterEchoSweep ? .vocalSafeCut : .filterEchoSweep
                blendDur = isFullLength ? min(max(16.0 * beatPeriod, 8.0), 17.5) : 7.5
                reason = "baseline_key_safe_\(style.displayName)"
            } else if outHasVocalsAtEnd && harmonicallyCompatible && lastStyle != .mashupVocalOverBeat {
                style = .mashupVocalOverBeat
                blendDur = min(max(32.0 * beatPeriod, 12.0), 24.0)
                reason = "baseline_vocal_over_beat"
            } else if outIsInstrumentalTail && inHasVocals && harmonicallyCompatible && lastStyle != .mashupReverseOverBeat {
                style = .mashupReverseOverBeat
                blendDur = min(max(32.0 * beatPeriod, 12.0), 26.0)
                reason = "baseline_reverse_vocal"
            } else {
                let candidates: [LiquidMixTransitionStyle] = harmonicallyCompatible
                    ? [.mashupStemBridge, .rhythmicBeatGate, .mashupVocalOverBeat, .filterEchoSweep, .beatLockBlend, .tapeStopDrop, .quickDropCut]
                    : [.filterEchoSweep, .rhythmicBeatGate, .vocalSafeCut, .quickDropCut, .tapeStopDrop]
                style = candidates.first(where: { !recent.contains($0) })
                    ?? candidates.first(where: { $0 != lastStyle })
                    ?? .beatLockBlend
                switch style {
                case .tapeStopDrop, .quickDropCut, .vocalSafeCut:
                    blendDur = min(max(16.0 * beatPeriod, 7.0), 15.0)
                case .rhythmicBeatGate:
                    blendDur = min(max(32.0 * beatPeriod, 14.0), 21.0)
                case .filterEchoSweep:
                    blendDur = min(max(32.0 * beatPeriod, 12.0), 20.0)
                default:
                    blendDur = min(max(32.0 * beatPeriod, 12.0), 24.0)
                }
                reason = "baseline_\(style.displayName)"
            }
        }

        let effectiveOutEnd = (outgoing.contentEndSeconds > outgoing.durationSeconds * 0.5 && outgoing.contentEndSeconds < outgoing.durationSeconds)
            ? min(outgoing.durationSeconds, outgoing.contentEndSeconds + 0.35)
            : outgoing.durationSeconds

        let tailReserve = preHold + blendDur + 0.5
        let maxTrigger = max(1.0, effectiveOutEnd - tailReserve)
        let desiredLead = (style == .quickDropCut || style == .vocalSafeCut || style == .atmosphericEchoFade)
            ? blendDur + 1.0
            : preHold + blendDur + 1.0

        var baseOutroTarget = outgoing.suggestedOutroStartSeconds
        if outHasRepeatedWords && repeatedAnchorSec > outgoing.durationSeconds * 0.45 {
            baseOutroTarget = repeatedAnchorSec
        } else if let outLyrics, outLyrics.hasSyncedLyrics,
                  outLyrics.estimatedLastSungEndSeconds >= outgoing.durationSeconds * 0.50,
                  outLyrics.outroInstrumentalSeconds >= 5.0 {
            baseOutroTarget = max(outLyrics.estimatedLastSungEndSeconds, outgoing.suggestedOutroStartSeconds)
        }
        var targetTrigger = min(baseOutroTarget - preHold, effectiveOutEnd - desiredLead)
        if style == .quickDropCut {
            targetTrigger = max(targetTrigger, effectiveOutEnd - desiredLead - 3.0)
        }
        var triggerOut = min(max(targetTrigger, max(1.0, outgoing.durationSeconds * 0.45)), maxTrigger)

        let preHoldSrcAdv = computePreHoldSourceAdvance(preHold, outTempoRatio: outLoopRate)
        if isBeatMatched && outgoing.downbeats.count >= 2 {
            let desiredBlendStart = triggerOut + preHoldSrcAdv
            let lyricFloor: Double
            if !outHasRepeatedWords, let outLyrics, outLyrics.hasSyncedLyrics, outLyrics.outroInstrumentalSeconds >= 5.0 {
                lyricFloor = outLyrics.estimatedLastSungEndSeconds - 0.35
            } else if outHasRepeatedWords {
                lyricFloor = repeatedAnchorSec - 1.0
            } else {
                lyricFloor = 0.0
            }
            let eligible = outgoing.downbeats.first { db in
                db >= max(lyricFloor, desiredBlendStart - 1.5) && db <= desiredBlendStart + 2.5
            }
            let snappedBlend = eligible ?? snapToNearestMarker(
                desiredBlendStart,
                markers: outgoing.downbeats,
                maxShiftSec: min(2.4, (60.0 / outNormBpm) * 2.0)
            )
            let snappedTrigger = snappedBlend - preHoldSrcAdv
            if snappedTrigger >= outgoing.durationSeconds * 0.45 && snappedTrigger <= maxTrigger {
                triggerOut = snappedTrigger
            }
        }

        let maxIncomingEntry = max(0.0, incoming.durationSeconds - blendDur - 2.0)
        var incomingEntry = min(max(incoming.suggestedEntrySeconds, 0.0), maxIncomingEntry)
        if isBeatMatched {
            incomingEntry = alignIncomingPhase(
                blendStartOutSec: triggerOut + preHoldSrcAdv,
                baseIncomingEntrySec: incomingEntry,
                maxIncomingEntrySec: maxIncomingEntry,
                outgoing: outgoing,
                incoming: incoming,
                outNormBpm: outNormBpm,
                inNormBpm: inNormBpm,
                matchedBpm: matchedBpm,
                outTempoRatio: outLoopRate,
                inTempoRatio: inTempoRate
            )
        }

        let harmScore: Float
        let keyIdxA = LiquidMixBeatTracker.camelotIndex(from: outgoing.camelotKey)
        let keyIdxB = LiquidMixBeatTracker.camelotIndex(from: incoming.camelotKey)
        if keyIdxA >= 0 && keyIdxB >= 0 {
            let d = LiquidMixEncoderEngine.camelotDistance(keyIdxA, keyIdxB)
            harmScore = Float(max(0.0, 1.0 - Double(d) / 6.0))
        } else {
            harmScore = harmonicallyCompatible ? 0.9 : 0.5
        }

        let periodEst = matchedBpm > 30 ? 60.0 / matchedBpm : 0.5
        let estBars = max(2, min(16, Int(round(blendDur / (4.0 * periodEst)))))

        return LiquidMixTransitionPlan(
            shouldMix: true,
            style: style,
            mixTriggerOutSec: triggerOut,
            preHoldSeconds: preHold,
            blendDurationSeconds: blendDur,
            handoverFraction: 0.50,
            incomingEntrySec: incomingEntry,
            outgoingLoopTempoRatio: outLoopRate,
            incomingTempoRatio: isBeatMatched ? inTempoRate : 1.0,
            incomingGain: loudnessGain,
            isBeatMatched: isBeatMatched,
            useBeatLoop: false,
            loopBeatsSeconds: 0.0,
            matchedBpm: matchedBpm,
            outgoingBpm: outNormBpm >= minBpm ? outNormBpm * Double(outLoopRate) : 0.0,
            incomingBpm: inNormBpm >= minBpm ? inNormBpm : 0.0,
            harmonyScore: harmScore,
            phraseBars: estBars,
            usedLiquidMix: false,
            neuralMixerCurves: nil,
            mixerPrediction: nil,
            vocalCueReason: reason,
            outAnalysis: outgoing,
            inAnalysis: incoming,
            source: .baselineHeuristic
        )
    }

    public static func alignPlanForActualTrigger(
        _ plan: LiquidMixTransitionPlan,
        outgoing: LiquidMixAnalysisResult,
        incoming: LiquidMixAnalysisResult,
        actualTriggerOutSec: Double
    ) -> LiquidMixTransitionPlan {
        guard plan.shouldMix else { return plan }
        let outNormBpm = normalizeDjBpm(outgoing.estimatedBpm)
        let inNormBpm = normalizeDjBpm(incoming.estimatedBpm)
        var updatedEntry = plan.incomingEntrySec

        let remainingOut = max(2.0, outgoing.durationSeconds - actualTriggerOutSec - 0.35)
        let preHold = min(plan.preHoldSeconds, max(0.0, remainingOut * 0.20))
        let blendDur = min(max(plan.blendDurationSeconds, 3.0), max(3.0, remainingOut - preHold))

        if plan.isBeatMatched && outNormBpm >= minBpm && inNormBpm >= minBpm {
            let maxIn = max(0.0, incoming.durationSeconds - blendDur - 2.0)
            let preHoldSrcAdv = computePreHoldSourceAdvance(preHold, outTempoRatio: plan.outgoingLoopTempoRatio)
            updatedEntry = alignIncomingPhase(
                blendStartOutSec: actualTriggerOutSec + preHoldSrcAdv,
                baseIncomingEntrySec: plan.incomingEntrySec,
                maxIncomingEntrySec: maxIn,
                outgoing: outgoing,
                incoming: incoming,
                outNormBpm: outNormBpm,
                inNormBpm: inNormBpm,
                matchedBpm: plan.matchedBpm,
                outTempoRatio: plan.outgoingLoopTempoRatio,
                inTempoRatio: plan.incomingTempoRatio
            )
        }

        var copy = plan
        copy.preHoldSeconds = preHold
        copy.blendDurationSeconds = blendDur
        copy.incomingEntrySec = updatedEntry
        return copy
    }

    private static func alignIncomingPhase(
        blendStartOutSec: Double,
        baseIncomingEntrySec: Double,
        maxIncomingEntrySec: Double,
        outgoing: LiquidMixAnalysisResult,
        incoming: LiquidMixAnalysisResult,
        outNormBpm: Double,
        inNormBpm: Double,
        matchedBpm: Double,
        outTempoRatio: Float,
        inTempoRatio: Float
    ) -> Double {
        let outPeriod = matchedBpm > 30.0
            ? (60.0 / matchedBpm) * max(0.5, Double(outTempoRatio))
            : 60.0 / max(minBpm, outNormBpm)
        let inPeriod = matchedBpm > 30.0
            ? (60.0 / matchedBpm) * max(0.5, Double(inTempoRatio))
            : 60.0 / max(minBpm, inNormBpm)

        var targetBarBeat = 0
        let hasOutBar = outgoing.downbeats.count >= 4 && isRegularDownbeatGrid(outgoing.downbeats, beatPeriod: outPeriod)
        let hasInBar = incoming.downbeats.count >= 3 && isRegularDownbeatGrid(incoming.downbeats, beatPeriod: inPeriod)
        if hasOutBar && hasInBar {
            let nearestOutDb = findNearestMarker(outgoing.downbeats, target: blendStartOutSec)
            let deltaOutBeats = Int(round((blendStartOutSec - nearestOutDb) / outPeriod))
            targetBarBeat = ((deltaOutBeats % 4) + 4) % 4
        }

        var baseEntry = baseIncomingEntrySec
        if incoming.downbeats.count >= 2 {
            let desiredTarget = hasInBar ? max(0.0, baseEntry - Double(targetBarBeat) * inPeriod) : baseEntry
            let maxForwardSnap = baseEntry <= 1.2 ? 1.6 * inPeriod : 4.0 * inPeriod
            if let barSnap = incoming.downbeats.first(where: {
                $0 >= max(0.0, desiredTarget - 1.5 * inPeriod) && $0 <= min(maxIncomingEntrySec, desiredTarget + maxForwardSnap)
            }), barSnap > 0.0 {
                baseEntry = min(max(barSnap + (hasInBar ? Double(targetBarBeat) * inPeriod : 0.0), 0.0), maxIncomingEntrySec)
            }
        }

        let outAnchor = !outgoing.beats.isEmpty
            ? findNearestMarker(outgoing.beats, target: blendStartOutSec)
            : (!outgoing.downbeats.isEmpty ? findNearestMarker(outgoing.downbeats, target: blendStartOutSec) : outgoing.beatPhaseSeconds)
        let inAnchor = !incoming.beats.isEmpty
            ? findNearestMarker(incoming.beats, target: baseEntry)
            : (!incoming.downbeats.isEmpty ? findNearestMarker(incoming.downbeats, target: baseEntry) : incoming.beatPhaseSeconds)

        let outPhaseFrac = positiveModulo(blendStartOutSec - outAnchor, outPeriod) / outPeriod
        let inPhaseFrac = positiveModulo(baseEntry - inAnchor, inPeriod) / inPeriod
        var deltaFrac = positiveModulo(outPhaseFrac - inPhaseFrac, 1.0)
        if deltaFrac > 0.5 { deltaFrac -= 1.0 }

        var alignedEntry = baseEntry + deltaFrac * inPeriod
        if alignedEntry < 0.0 { alignedEntry += inPeriod }
        return min(max(alignedEntry, 0.0), maxIncomingEntrySec)
    }

    // MARK: - Lyric Cue Extraction Helper

    public static func extractLyricCues(
        lines: [(startSec: Double, endSec: Double?, text: String)],
        isSynchronized: Bool,
        trackDurationSec: Double
    ) -> LiquidMixLyricCues {
        guard isSynchronized, !lines.isEmpty else { return LiquidMixLyricCues() }
        let nonEmpty = lines.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        guard let first = nonEmpty.first, let last = nonEmpty.last else { return LiquidMixLyricCues() }

        let firstSung = max(0.0, first.startSec)
        let estLastEnd = min(trackDurationSec, last.endSec ?? (last.startSec + 3.2))
        let outroInst = max(0.0, trackDurationSec - estLastEnd)

        var gaps: [LiquidMixLyricGap] = []
        var counts: [String: Int] = [:]
        for line in nonEmpty {
            let norm = line.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if norm.count >= 6 { counts[norm, default: 0] += 1 }
        }

        var firstHook = -1.0
        var repeatedOutroStart = 0.0
        var hasRepeatedOutro = false

        for idx in 0..<nonEmpty.count {
            let line = nonEmpty[idx]
            let norm = line.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if (counts[norm] ?? 0) >= 2 {
                if firstHook < 0 && line.startSec <= 24.0 {
                    firstHook = line.startSec
                }
                if !hasRepeatedOutro && trackDurationSec - line.startSec <= 45.0 && line.startSec >= trackDurationSec * 0.45 {
                    hasRepeatedOutro = true
                    repeatedOutroStart = line.startSec
                }
            }
            if idx + 1 < nonEmpty.count {
                let endCurrent = line.endSec ?? (line.startSec + 2.5)
                let nextStart = nonEmpty[idx + 1].startSec
                if nextStart - endCurrent >= 1.2 {
                    gaps.append(LiquidMixLyricGap(startSec: endCurrent, endSec: nextStart))
                }
            }
        }

        return LiquidMixLyricCues(
            hasSyncedLyrics: true,
            firstSungSeconds: firstSung,
            estimatedLastSungEndSeconds: estLastEnd,
            outroInstrumentalSeconds: outroInst,
            hasRepeatedOutroPhrase: hasRepeatedOutro,
            repeatedOutroStartSeconds: repeatedOutroStart,
            firstHookStartSeconds: firstHook,
            vocalGaps: gaps
        )
    }

    // MARK: - Signal & Math Utilities

    private static func makeDisabledPlan(
        outgoing: LiquidMixAnalysisResult,
        incoming: LiquidMixAnalysisResult,
        reason: String
    ) -> LiquidMixTransitionPlan {
        LiquidMixTransitionPlan(
            shouldMix: false,
            style: .auto,
            mixTriggerOutSec: outgoing.durationSeconds,
            preHoldSeconds: 0.0,
            blendDurationSeconds: 0.0,
            handoverFraction: 0.50,
            incomingEntrySec: 0.0,
            outgoingLoopTempoRatio: 1.0,
            incomingTempoRatio: 1.0,
            incomingGain: 1.0,
            isBeatMatched: false,
            useBeatLoop: false,
            loopBeatsSeconds: 0.0,
            matchedBpm: 0.0,
            outgoingBpm: 0.0,
            incomingBpm: 0.0,
            harmonyScore: 0.5,
            phraseBars: 0,
            usedLiquidMix: false,
            neuralMixerCurves: nil,
            mixerPrediction: nil,
            vocalCueReason: reason,
            outAnalysis: outgoing,
            inAnalysis: incoming,
            source: .crossfadeFallback
        )
    }

    private static func computeRms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0.0 }
        var sum = 0.0
        for s in samples where s.isFinite {
            let d = Double(s)
            sum += d * d
        }
        return sqrt(sum / Double(samples.count))
    }

    private static func detectFirstAudibleSeconds(mono: [Float], sampleRate: Int, windowStartSec: Double) -> Double {
        let block = max(128, sampleRate / 50)
        for start in stride(from: 0, to: mono.count, by: block) {
            let end = min(mono.count, start + block)
            var peak: Float = 0
            for i in start..<end { peak = max(peak, abs(mono[i])) }
            if peak >= 0.015 {
                return windowStartSec + Double(start) / Double(sampleRate)
            }
        }
        return windowStartSec
    }

    private static func detectContentEndSeconds(mono: [Float], sampleRate: Int, windowStartSec: Double, totalDurationSec: Double) -> Double {
        let block = max(128, sampleRate / 20)
        var lastAudible = mono.count
        for start in stride(from: mono.count - block, through: 0, by: -block) {
            let end = min(mono.count, start + block)
            var sum = 0.0
            for i in max(0, start)..<end {
                let d = Double(mono[i])
                sum += d * d
            }
            if sqrt(sum / Double(max(1, end - max(0, start)))) >= 0.008 {
                lastAudible = end
                break
            }
        }
        return min(totalDurationSec, windowStartSec + Double(lastAudible) / Double(sampleRate))
    }

    private static func meanSeqColumn(_ seq: [Float], col: Int, from: Int, to: Int) -> Float {
        var sum = 0.0
        var cnt = 0
        for i in max(0, from)..<min(LiquidMixTrackProfile.steps, to) {
            let o = i * LiquidMixTrackProfile.inDim
            if seq[o + 150] > 0.5 {
                sum += Double(seq[o + col])
                cnt += 1
            }
        }
        return cnt > 0 ? Float(sum / Double(cnt)) : 0
    }

    private static func isRegularDownbeatGrid(_ downbeats: [Double], beatPeriod: Double) -> Bool {
        guard downbeats.count >= 3, beatPeriod > 0.1 else { return false }
        var regularCount = 0
        for i in 1..<downbeats.count {
            let beatsBetween = (downbeats[i] - downbeats[i - 1]) / beatPeriod
            if beatsBetween >= 3.3 && beatsBetween <= 4.7 { regularCount += 1 }
        }
        return regularCount >= (downbeats.count - 1) / 2
    }

    private static func findNearestMarker(_ markers: [Double], target: Double) -> Double {
        var best = markers[0]
        var bestDist = abs(target - best)
        for m in markers.dropFirst() {
            let d = abs(target - m)
            if d < bestDist {
                bestDist = d
                best = m
            }
        }
        return best
    }

    private static func snapToNearestMarker(_ targetSec: Double, markers: [Double], maxShiftSec: Double) -> Double {
        guard !markers.isEmpty else { return targetSec }
        let best = findNearestMarker(markers, target: targetSec)
        return abs(best - targetSec) <= maxShiftSec ? best : targetSec
    }

    private static func positiveModulo(_ value: Double, _ mod: Double) -> Double {
        let r = value.truncatingRemainder(dividingBy: mod)
        return r < 0 ? r + mod : r
    }
}
