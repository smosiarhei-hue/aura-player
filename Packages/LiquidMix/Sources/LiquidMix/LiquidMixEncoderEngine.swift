import Foundation

public actor LiquidMixEncoderEngine {
    public static let shared = LiquidMixEncoderEngine()

    public static let steps = LiquidMixTrackProfile.steps
    public static let inDim = LiquidMixTrackProfile.inDim
    public static let channels = LiquidMixTrackProfile.channels

    private var encoderSession: LiquidMixOrtSession?
    private var mixerSession: LiquidMixOrtSession?
    private var loadedEncoderPath: String?
    private var loadedMixerPath: String?

    public init() {}

    public func unloadSessions() async {
        let oldEnc = encoderSession
        let oldMix = mixerSession
        encoderSession = nil
        mixerSession = nil
        loadedEncoderPath = nil
        loadedMixerPath = nil
        if let oldEnc { await oldEnc.close() }
        if let oldMix { await oldMix.close() }
    }

    public func analyze(
        mono: [Float],
        sampleRate: Int,
        offsetSeconds: Double,
        explicitEncoderURL: URL? = nil
    ) async -> LiquidMixTrackProfile? {
        let encURL: URL?
        if let explicitEncoderURL {
            encURL = explicitEncoderURL
        } else {
            encURL = await LiquidMixModelStore.shared.localURL(for: .encoder)?.url
        }
        guard let encURL else { return nil }

        let m22 = LiquidMixResampler.resampleMono(mono, from: sampleRate, to: LiquidMixFeatures.sampleRate)
        let (feats, frames) = LiquidMixFeatures.compute(mono22050: m22)
        guard frames >= 300, !feats.isEmpty else { return nil }

        guard let encoder = getOrCreateEncoder(modelURL: encURL) else { return nil }
        let input = LiquidMixTensorInput(
            name: "features",
            data: feats,
            dims: [1, Int64(frames), Int64(LiquidMixFeatures.featDim)]
        )
        let outNames = [
            "beat_logits", "downbeat_logits", "stem_activity",
            "section_logits", "drop_logits", "key_logits",
            "mood_pred", "phrase_logits", "latent_proj"
        ]
        guard let outputs = try? await encoder.run(inputs: [input], outputNames: outNames),
              outputs.count == outNames.count else {
            return nil
        }

        return Self.buildProfile(
            beatL: outputs[0].data,
            downL: outputs[1].data,
            stem: outputs[2].data,
            sectionL: outputs[3].data,
            dropL: outputs[4].data,
            keyL: outputs[5].data,
            mood: outputs[6].data,
            phraseL: outputs[7].data,
            latent: outputs[8].data,
            frames: frames,
            offsetSeconds: offsetSeconds
        )
    }

    public func predict(
        outgoing: LiquidMixTrackProfile,
        incoming: LiquidMixTrackProfile,
        recentStyles: [LiquidMixTransitionStyle]?,
        beatMatched: Bool,
        keyClash: Bool,
        preferVocalOverBeat: Bool = false,
        explicitMixerURL: URL? = nil
    ) async -> LiquidMixPrediction? {
        let mixURL: URL?
        if let explicitMixerURL {
            mixURL = explicitMixerURL
        } else {
            mixURL = await LiquidMixModelStore.shared.localURL(for: .mixer)?.url
        }
        guard let mixURL, let mixer = getOrCreateMixer(modelURL: mixURL) else {
            return nil
        }

        let ctx = Self.pairContext(outgoing, incoming)
        let inputs = [
            LiquidMixTensorInput(name: "out_seq", data: outgoing.seqOut, dims: [1, Int64(Self.steps), Int64(Self.inDim)]),
            LiquidMixTensorInput(name: "in_seq", data: incoming.seqIn, dims: [1, Int64(Self.steps), Int64(Self.inDim)]),
            LiquidMixTensorInput(name: "pair_ctx", data: ctx, dims: [1, 16])
        ]
        let outNames = [
            "style_logits", "phrase_bars_logits",
            "out_cue_logits", "in_cue_logits",
            "loop_logits", "mixer_curves"
        ]
        guard let outputs = try? await mixer.run(inputs: inputs, outputNames: outNames),
              outputs.count == outNames.count else {
            return nil
        }

        let style = outputs[0].data
        let bars = outputs[1].data
        let cueA = outputs[2].data
        let cueB = outputs[3].data
        let loop = outputs[4].data
        let curves = outputs[5].data
        guard bars.count >= 4, cueA.count >= Self.steps, cueB.count >= Self.steps, loop.count >= 4 else {
            return nil
        }

        let outVocal = Self.meanSeqCol(outgoing.seqOut, col: 128, from: Self.steps - 24, to: Self.steps)
        let inVocal = Self.meanSeqCol(incoming.seqIn, col: 128, from: 0, to: 24)
        // Deterministic FNV-1a style seed (no Int.min abs() overflow)
        let pairSeed = Self.computeDeterministicPairSeed(
            bpmA: outgoing.bpm,
            keyA: outgoing.keyIndex,
            bpmB: incoming.bpm,
            keyB: incoming.keyIndex,
            historyCount: recentStyles?.count ?? 0
        )

        let probs = Self.softmaxWithTemperature(style, temperature: 1.0)
        let pick = Self.selectDiverseStyle(
            styleLogits: style,
            recentStyles: recentStyles,
            beatMatched: beatMatched,
            keyClash: keyClash,
            outVocal: outVocal,
            inVocal: inVocal,
            pairSeed: pairSeed,
            preferVocalOverBeat: preferVocalOverBeat
        )
        guard pick >= 0 else { return nil }

        // Dynamic automatic 2/4/8/16 bar phrase selection driven by neural phrase_bars_logits
        let barOptions = [2, 4, 8, 16]
        let maxBarsIdx = !beatMatched ? 2 : ((keyClash || pick == 5) ? 2 : 3)
        var barIdx = 0
        for i in 1...maxBarsIdx {
            if bars[i] > bars[barIdx] { barIdx = i }
        }
        if outgoing.validBeats >= 32 && maxBarsIdx >= 2 && !(pick == 4 || pick == 6) && barIdx < 2 {
            barIdx = 2
        }
        if !beatMatched && barIdx < 1 { barIdx = 1 }
        var barsVal = barOptions[barIdx]
        let minAllowedBars = (!beatMatched && outgoing.validBeats >= 16) ? 4 : 2
        while barsVal > minAllowedBars && outgoing.validBeats < barsVal * 4 && barIdx > 0 {
            barIdx -= 1
            barsVal = barOptions[barIdx]
        }

        let bb = barsVal * 4
        let lo = Self.steps - outgoing.validBeats
        let hiCue = Self.steps - bb
        var outCue = -1
        var bestL = -Float.greatestFiniteMagnitude
        if hiCue >= max(lo, 0) {
            for i in max(lo, 0)...hiCue {
                guard Self.isDownbeat(outgoing.seqOut, step: i) else { continue }
                if cueA[i] > bestL {
                    bestL = cueA[i]
                    outCue = i
                }
            }
        }
        if outCue < 0 { outCue = max(0, max(lo, hiCue)) }

        var inCue = 0
        bestL = -Float.greatestFiniteMagnitude
        let inLimit = min(16, incoming.validBeats)
        for i in 0..<inLimit {
            guard Self.isDownbeat(incoming.seqIn, step: i) else { continue }
            if cueB[i] > bestL {
                bestL = cueB[i]
                inCue = i
            }
        }

        var loopIdx = 0
        for i in 1..<4 where loop[i] > loop[loopIdx] {
            loopIdx = i
        }

        let barProbs = Self.softmaxWithTemperature(Array(bars.prefix(4)), temperature: 1.0)
        let loopProbs = Self.softmaxWithTemperature(Array(loop.prefix(4)), temperature: 1.0)

        return LiquidMixPrediction(
            styleIndex: pick,
            styleProbs: probs,
            phraseBars: barsVal,
            phraseBarsProbs: barProbs,
            outCueStep: outCue,
            inCueStep: inCue,
            loopMode: loopIdx,
            loopProbs: loopProbs,
            curves: curves
        )
    }

    public func refine(
        baseline: LiquidMixTransitionPlan,
        outgoing: LiquidMixAnalysisResult,
        incoming: LiquidMixAnalysisResult,
        recentStyles: [LiquidMixTransitionStyle]?,
        inLyrics: LiquidMixLyricCues? = nil,
        outLyrics: LiquidMixLyricCues? = nil
    ) async -> LiquidMixTransitionPlan {
        guard baseline.shouldMix,
              let lo = outgoing.liquidMix,
              let li = incoming.liquidMix else {
            return baseline
        }

        let gKeyA = LiquidMixBeatTracker.camelotIndex(from: outgoing.camelotKey)
        let gKeyB = LiquidMixBeatTracker.camelotIndex(from: incoming.camelotKey)
        let useLmxA = gKeyA < 0 || (lo.keyProb >= 0.16 && lo.keyProb >= outgoing.keyConfidence * 0.65)
        let useLmxB = gKeyB < 0 || (li.keyProb >= 0.16 && li.keyProb >= incoming.keyConfidence * 0.65)
        let effKeyA = useLmxA ? lo.keyIndex : gKeyA
        let effKeyB = useLmxB ? li.keyIndex : gKeyB
        let effConfA = (effKeyA == gKeyA && effKeyA == lo.keyIndex)
            ? max(outgoing.keyConfidence, lo.keyProb)
            : (useLmxA ? lo.keyProb : outgoing.keyConfidence)
        let effConfB = (effKeyB == gKeyB && effKeyB == li.keyIndex)
            ? max(incoming.keyConfidence, li.keyProb)
            : (useLmxB ? li.keyProb : incoming.keyConfidence)
        let minKeyConf = min(effConfA, effConfB)
        let maxKeyConf = max(effConfA, effConfB)
        let camelotDist = Self.camelotDistance(effKeyA, effKeyB)
        let harmonyScore = Float(max(0.0, 1.0 - Double(camelotDist) / 6.0))
        // Never flag a key clash or trigger pitch shifting when either track's key confidence is unreliable.
        let keyClash = (camelotDist >= 2 && minKeyConf >= 0.28)
            || (!LiquidMixBeatTracker.isHarmonicallyCompatible(outgoing.camelotKey, incoming.camelotKey)
                && outgoing.keyConfidence >= 0.28 && incoming.keyConfidence >= 0.28)

        let firstVocLyr = (inLyrics?.hasSyncedLyrics == true) ? (inLyrics?.firstSungSeconds ?? -1.0) : -1.0
        let firstVocNeural = incoming.firstVocalSeconds >= 0.02
            ? incoming.firstVocalSeconds
            : Self.findFirstVocalStepSeconds(li)
        let firstVocSecB: Double
        if firstVocLyr >= 1.5 {
            firstVocSecB = firstVocNeural >= 1.5 ? min(firstVocLyr, firstVocNeural) : firstVocLyr
        } else if firstVocLyr >= 0.0 {
            firstVocSecB = firstVocNeural >= 0.02 ? min(firstVocLyr, firstVocNeural) : firstVocLyr
        } else {
            firstVocSecB = firstVocNeural
        }

        let outVocal = max(Self.meanSeqCol(lo.seqOut, col: 128, from: Self.steps - 24, to: Self.steps), Float(outgoing.vocalPresenceScore) * 0.85)
        let inVocal = max(Self.meanSeqCol(li.seqIn, col: 128, from: 0, to: 24), Float(incoming.vocalPresenceScore) * 0.85)
        let outTailVocal = Self.meanSeqCol(lo.seqOut, col: 128, from: Self.steps - 8, to: Self.steps)
        let outVal = Self.meanSeqCol(lo.seqOut, col: 144, from: Self.steps - 24, to: Self.steps)
        let inVal = Self.meanSeqCol(li.seqIn, col: 144, from: 0, to: 24)
        let outAro = Self.meanSeqCol(lo.seqOut, col: 145, from: Self.steps - 24, to: Self.steps)
        let inAro = Self.meanSeqCol(li.seqIn, col: 145, from: 0, to: 24)
        let moodClash = abs(inVal - outVal) >= 0.38 || abs(inAro - outAro) >= 0.42
        let (hasTeaseB, _, dropSecB) = Self.detectIncomingIntroStructure(li, inLyrics: inLyrics)

        let hasRepeatedHookA = (outLyrics?.hasRepeatedOutroPhrase == true) || outgoing.repeatingVocalOutroSeconds > 0.0
        let preferVocalOverBeat = baseline.isBeatMatched && !moodClash && outVocal >= 0.22
            && (firstVocSecB >= 4.0 || hasTeaseB || hasRepeatedHookA || inVocal < 0.36)

        guard let pred = await predict(
            outgoing: lo,
            incoming: li,
            recentStyles: recentStyles,
            beatMatched: baseline.isBeatMatched,
            keyClash: keyClash,
            preferVocalOverBeat: preferVocalOverBeat
        ) else {
            return baseline
        }

        var style = pred.chosenStyle
        if style == .mashupReverseOverBeat && (inVocal < 0.10 || keyClash || moodClash || outTailVocal >= 0.30) {
            style = baseline.isBeatMatched
                ? (keyClash ? .filterEchoSweep : .beatLockBlend)
                : .filterEchoSweep
        }

        let period = baseline.matchedBpm > 0 ? 60.0 / baseline.matchedBpm : 60.0 / max(60.0, lo.bpm)
        var bars = pred.phraseBars
        let preHold = (baseline.isBeatMatched && abs(baseline.outgoingLoopTempoRatio - 1.0) > 0.012) ? baseline.preHoldSeconds : 0.0
        let preSrc = LiquidMixAnalyzer.computePreHoldSourceAdvance(preHold, outTempoRatio: baseline.outgoingLoopTempoRatio)
        var tCue = lo.outStepTimes[pred.outCueStep]
        if tCue.isNaN { return baseline }
        if baseline.isBeatMatched && !Self.isDownbeat(lo.seqOut, step: pred.outCueStep) {
            tCue = Self.findClosestStepTime(
                lo.outStepTimes,
                seq: lo.seqOut,
                target: tCue,
                minTime: tCue - 2.0 * period,
                maxTime: tCue + 2.0 * period,
                downbeatOnly: true
            ) ?? tCue
        }

        let effectiveOutEnd = (outgoing.contentEndSeconds > outgoing.durationSeconds * 0.5 && outgoing.contentEndSeconds < outgoing.durationSeconds)
            ? min(outgoing.durationSeconds, outgoing.contentEndSeconds + 0.35)
            : outgoing.durationSeconds

        if baseline.isBeatMatched && bars >= 4 && Double(bars * 4) * period < 16.0 && bars * 2 <= 16 && lo.validBeats >= bars * 8 {
            bars *= 2
        } else if bars == 4 &&
                  outgoing.durationSeconds >= 60.0 &&
                  incoming.durationSeconds >= 45.0 &&
                  lo.validBeats >= 24 &&
                  style != .tapeStopDrop &&
                  Double(8 * 4) * period <= 24.5 &&
                  lo.validBeats >= 32 {
            bars = 8
        }

        let estBlend = min(24.5, Double(bars * 4) * period)
        if (style == .mashupVocalOverBeat || style == .mashupStemBridge),
           let outLyrics,
           outLyrics.hasRepeatedOutroPhrase,
           outLyrics.repeatedOutroStartSeconds > outgoing.durationSeconds * 0.45,
           effectiveOutEnd - outLyrics.repeatedOutroStartSeconds >= estBlend + 0.4,
           effectiveOutEnd - outLyrics.repeatedOutroStartSeconds <= 36.0 {
            tCue = Self.findClosestStepTime(
                lo.outStepTimes,
                seq: lo.seqOut,
                target: outLyrics.repeatedOutroStartSeconds,
                minTime: outLyrics.repeatedOutroStartSeconds - 2.2 * period,
                maxTime: outLyrics.repeatedOutroStartSeconds + 2.2 * period,
                downbeatOnly: baseline.isBeatMatched
            ) ?? outLyrics.repeatedOutroStartSeconds
        } else if let outLyrics,
                  outLyrics.hasSyncedLyrics,
                  outLyrics.outroInstrumentalSeconds >= 5.5,
                  !(style == .mashupVocalOverBeat || style == .mashupStemBridge),
                  outLyrics.estimatedLastSungEndSeconds + estBlend * 0.72 <= effectiveOutEnd {
            let postSungFloor = max(outgoing.durationSeconds * 0.45, outLyrics.estimatedLastSungEndSeconds - 0.45)
            if tCue < postSungFloor {
                tCue = Self.findClosestStepTime(
                    lo.outStepTimes,
                    seq: lo.seqOut,
                    target: postSungFloor,
                    minTime: postSungFloor - 0.5,
                    maxTime: effectiveOutEnd - estBlend * 0.65,
                    downbeatOnly: baseline.isBeatMatched
                ) ?? postSungFloor
            }
        }

        var blend = 0.0
        var trigger = 0.0
        var ok = false
        var useBeatLoop = false
        var loopSec = 0.0
        let minOutStart = outgoing.durationSeconds * 0.45

        while bars >= 2 {
            blend = Double(bars * 4) * period
            if !baseline.isBeatMatched {
                blend = bars >= 8 ? min(max(blend, 10.5), 13.5) : min(max(blend, 6.2), 10.0)
            }
            blend = min(blend, 24.5)
            trigger = tCue - preSrc
            if trigger >= minOutStart && trigger + preSrc + blend <= effectiveOutEnd - 0.35 {
                ok = true
                break
            }
            if let earlierCue = Self.findClosestStepTime(
                lo.outStepTimes,
                seq: lo.seqOut,
                target: max(minOutStart, effectiveOutEnd - preSrc - blend - 0.45),
                minTime: minOutStart + preSrc,
                maxTime: effectiveOutEnd - preSrc - blend - 0.35,
                downbeatOnly: true
            ) {
                trigger = earlierCue - preSrc
                ok = true
                break
            }
            if !baseline.isBeatMatched && bars <= 4 { break }
            bars /= 2
        }

        if (!ok || (style == .instrumentalLoopBridge && pred.loopMode > 0 && effectiveOutEnd - (trigger + preSrc) < blend + 1.0)) &&
            baseline.isBeatMatched && outTailVocal < 0.16 && outgoing.vocalPresenceScore < 0.35 {
            bars = max(4, pred.phraseBars)
            loopSec = min(max(4.0 * period, 1.5), 3.0)
            blend = min(max(Double(bars * 4) * period, 8.0), 32.0)
            let loopTrigger = max(outgoing.durationSeconds * 0.50, effectiveOutEnd - loopSec - preSrc - 0.85)
            if loopTrigger + loopSec + preSrc <= effectiveOutEnd - 0.15 {
                trigger = loopTrigger
                useBeatLoop = true
                ok = true
            }
        }
        guard ok, bars >= 2 else { return baseline }

        let predInTime = li.inStepTimes[pred.inCueStep].isNaN ? baseline.incomingEntrySec : li.inStepTimes[pred.inCueStep]
        let maxEntry = max(0.0, incoming.durationSeconds - blend - 3.5)
        var entry: Double
        if incoming.suggestedEntrySeconds >= 6.0 &&
            (firstVocSecB < 0.0 || incoming.suggestedEntrySeconds - firstVocSecB >= 4.5) &&
            incoming.suggestedEntrySeconds <= maxEntry {
            let leadFraction = style == .mashupReverseOverBeat
                ? 0.78
                : ((!baseline.isBeatMatched || keyClash || bars <= 4) ? 0.48 : 0.35)
            let desiredSkitSkip = max(0.0, incoming.suggestedEntrySeconds - blend * leadFraction)
            let minSkitWindow = max(0.0, incoming.suggestedEntrySeconds - blend * 0.72)
            entry = Self.findClosestStepTime(
                li.inStepTimes,
                seq: li.seqIn,
                target: desiredSkitSkip,
                minTime: minSkitWindow,
                maxTime: maxEntry,
                downbeatOnly: true
            ) ?? min(max(desiredSkitSkip, 0.0), maxEntry)
        } else if style == .mashupReverseOverBeat && firstVocSecB >= 1.5 {
            let desiredRevEntry = max(0.0, firstVocSecB - min(1.8, blend * 0.12))
            entry = Self.findClosestStepTime(
                li.inStepTimes,
                seq: li.seqIn,
                target: desiredRevEntry,
                minTime: max(0.0, firstVocSecB - blend * 0.24),
                maxTime: min(firstVocSecB + 0.25, maxEntry),
                downbeatOnly: true
            ) ?? min(max(desiredRevEntry, 0.0), maxEntry)
        } else if (style == .quickDropCut || style == .tapeStopDrop) && dropSecB > 1.5 {
            // Double-drop lock: align Track B's drop downbeat directly with Track A's BeatRoll/TapeStop release.
            let dropFrac = style == .quickDropCut ? 0.48 : 0.45
            let desiredDoubleDropEntry = max(0.0, dropSecB - blend * dropFrac)
            entry = Self.findClosestStepTime(
                li.inStepTimes,
                seq: li.seqIn,
                target: desiredDoubleDropEntry,
                minTime: 0.0,
                maxTime: min(maxEntry, max(0.5, dropSecB - 0.4)),
                downbeatOnly: true
            ) ?? min(max(desiredDoubleDropEntry, 0.0), maxEntry)
        } else if baseline.isBeatMatched && !keyClash && hasTeaseB && dropSecB > 1.5 && (firstVocSecB < 0.0 || firstVocSecB >= dropSecB - 0.5) {
            let desiredDropEntry = max(0.0, dropSecB - blend * 0.30)
            entry = Self.findClosestStepTime(
                li.inStepTimes,
                seq: li.seqIn,
                target: desiredDropEntry,
                minTime: 0.0,
                maxTime: min(maxEntry, max(0.5, dropSecB - 1.2)),
                downbeatOnly: true
            ) ?? min(max(desiredDropEntry, 0.0), maxEntry)
        } else if firstVocSecB >= 6.5 {
            let desiredStart = max(0.0, firstVocSecB - blend * 0.68)
            entry = Self.findClosestStepTime(
                li.inStepTimes,
                seq: li.seqIn,
                target: desiredStart,
                minTime: 0.0,
                maxTime: maxEntry,
                downbeatOnly: true
            ) ?? predInTime
        } else if firstVocSecB >= 0.0 {
            let targetShortStart = min(max(0.0, incoming.firstAudibleSeconds), max(0.0, firstVocSecB - 0.5))
            let capShort = min(max(0.75, firstVocSecB * 0.30), min(1.6, maxEntry))
            entry = Self.findClosestStepTime(
                li.inStepTimes,
                seq: li.seqIn,
                target: targetShortStart,
                minTime: 0.0,
                maxTime: capShort,
                downbeatOnly: true
            ) ?? min(max(targetShortStart, 0.0), capShort)
        } else {
            entry = predInTime
        }
        entry = min(max(entry, 0.0), maxEntry)

        if baseline.isBeatMatched {
            var temp = baseline
            temp.preHoldSeconds = preHold
            temp.blendDurationSeconds = blend
            temp.incomingEntrySec = entry
            let realigned = LiquidMixAnalyzer.alignPlanForActualTrigger(
                temp,
                outgoing: outgoing,
                incoming: incoming,
                actualTriggerOutSec: trigger
            )
            entry = min(max(realigned.incomingEntrySec, 0.0), maxEntry)
        }

        var vocSwitchT: Double
        var maxVocInT: Double? = nil
        if style == .mashupReverseOverBeat {
            vocSwitchT = 0.08
            let effectiveFirstVocB = firstVocSecB >= 0.0 ? firstVocSecB : (inVocal >= 0.28 ? entry + blend * 0.12 : -1.0)
            if effectiveFirstVocB >= 0.0 && effectiveFirstVocB <= entry + 3.5 {
                maxVocInT = min(max(max(0.11, (max(entry, effectiveFirstVocB) - entry) / max(1.0, blend)), 0.11), 0.20)
            }
        } else if outVocal < 0.20 {
            vocSwitchT = (firstVocSecB > entry + blend * 0.28 && firstVocSecB < entry + blend * 0.85)
                ? (firstVocSecB - entry) / blend
                : 0.48
            if inLyrics?.hasSyncedLyrics == true && firstVocLyr > entry + blend * 0.28 && firstVocLyr < entry + blend * 0.88 {
                maxVocInT = min(max((firstVocLyr - entry) / max(1.0, blend) - 0.02, 0.28), 0.86)
            }
        } else {
            if inLyrics?.hasSyncedLyrics == true && firstVocLyr > entry + blend * 0.25 && firstVocLyr < entry + blend * 0.88 {
                vocSwitchT = (firstVocLyr - entry) / blend
                maxVocInT = min(max(vocSwitchT, 0.25), 0.86)
            } else if firstVocSecB >= entry + blend * 0.46 && firstVocSecB <= entry + blend * 0.86 {
                vocSwitchT = (firstVocSecB - entry) / blend
            } else {
                vocSwitchT = style == .mashupVocalOverBeat ? 0.68 : (!baseline.isBeatMatched ? 0.60 : 0.64)
            }
        }

        if style != .mashupReverseOverBeat && style != .tapeStopDrop && style != .quickDropCut {
            let minSwT = style == .mashupVocalOverBeat ? 0.58 : (outVocal >= 0.20 ? 0.50 : ((!baseline.isBeatMatched || keyClash || bars <= 4) ? 0.38 : 0.44))
            let maxSwT = outVocal >= 0.20 ? 0.78 : ((!baseline.isBeatMatched || keyClash || bars <= 4) ? 0.64 : 0.78)
            vocSwitchT = Self.snapVocSwitchToPhrasePause(
                lo,
                blendStartSec: trigger + preSrc,
                blendDurationSec: blend,
                targetT: vocSwitchT,
                minT: minSwT,
                maxT: maxSwT,
                outLyrics: outLyrics
            )
        }

        let incomingDropT: Double? = (baseline.isBeatMatched && dropSecB > 1.5 && dropSecB < entry + blend * 0.62)
            ? min(max((dropSecB - entry) / max(1.0, blend), 0.16), 0.56)
            : nil

        let shapedCurves = Self.shapeDjMixerCurves(
            rawCurves: pred.curves,
            style: style,
            beatMatched: baseline.isBeatMatched,
            keyClash: keyClash,
            outVocal: outVocal,
            inVocal: inVocal,
            vocSwitchT: vocSwitchT,
            syncedLyricVocInT: maxVocInT,
            incomingDropT: incomingDropT
        )
        let handoverFraction = Self.computeHandoverFraction(shapedCurves)
        let outgoingBpm = baseline.outgoingBpm > 30.0
            ? baseline.outgoingBpm
            : lo.bpm * Double(baseline.outgoingLoopTempoRatio)

        var updated = baseline
        updated.style = style
        updated.mixTriggerOutSec = trigger
        updated.preHoldSeconds = preHold
        updated.blendDurationSeconds = blend
        updated.handoverFraction = handoverFraction
        updated.incomingEntrySec = entry
        updated.useBeatLoop = useBeatLoop
        updated.loopBeatsSeconds = loopSec
        updated.harmonyScore = harmonyScore
        updated.phraseBars = bars
        updated.usedLiquidMix = true
        updated.neuralMixerCurves = shapedCurves
        updated.mixerPrediction = pred
        updated.source = .neural16Bar
        updated.outgoingBpm = outgoingBpm
        updated.vocalCueReason = "lmx_\(style.displayName)_\(bars)bars"
            + (useBeatLoop ? "_loop" : "")
            + (baseline.isBeatMatched ? "_\(Int(round(baseline.matchedBpm)))bpm" : "")
        return updated
    }

    // MARK: - Private Session Init

    private func getOrCreateEncoder(modelURL: URL) -> LiquidMixOrtSession? {
        if let encoderSession, loadedEncoderPath == modelURL.path { return encoderSession }
        encoderSession = nil
        loadedEncoderPath = nil
        let threads = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        guard let created = try? LiquidMixOrtSession(
            modelURL: modelURL,
            intraOpThreads: threads,
            optimization: .basic,
            enableCoreML: false
        ) else { return nil }
        encoderSession = created
        loadedEncoderPath = modelURL.path
        return created
    }

    private func getOrCreateMixer(modelURL: URL) -> LiquidMixOrtSession? {
        if let mixerSession, loadedMixerPath == modelURL.path { return mixerSession }
        mixerSession = nil
        loadedMixerPath = nil
        let threads = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        guard let created = try? LiquidMixOrtSession(
            modelURL: modelURL,
            intraOpThreads: threads,
            optimization: .basic,
            enableCoreML: false
        ) else { return nil }
        mixerSession = created
        loadedMixerPath = modelURL.path
        return created
    }

    // MARK: - Exact Pure-Swift Algorithms (Public & Unit-Testable)

    public static func buildProfile(
        beatL: [Float],
        downL: [Float],
        stem: [Float],
        sectionL: [Float],
        dropL: [Float],
        keyL: [Float],
        mood: [Float],
        phraseL: [Float],
        latent: [Float],
        frames: Int,
        offsetSeconds: Double
    ) -> LiquidMixTrackProfile? {
        let fps = 50.0
        guard frames > 0,
              beatL.count >= frames, downL.count >= frames, phraseL.count >= frames,
              stem.count >= frames * 4, sectionL.count >= frames * 8, dropL.count >= frames * 3,
              mood.count >= frames * 2, latent.count >= frames * 128, keyL.count >= 24 else {
            return nil
        }

        var beatP = [Float](repeating: 0, count: frames)
        var downP = [Float](repeating: 0, count: frames)
        var phrP = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            beatP[i] = sigmoid(beatL[i])
            downP[i] = sigmoid(downL[i])
            phrP[i] = sigmoid(phraseL[i])
        }

        let beats = pickPeaks(beatP, threshold: 0.35, minDist: 11)
        guard beats.count >= 8 else { return nil }
        let downs = pickPeaks(downP, threshold: 0.30, minDist: 35)

        let nb = beats.count
        var gaps = (0..<(nb - 1)).map { Double(beats[$0 + 1] - beats[$0]) }
        gaps.sort()
        let med = gaps[gaps.count / 2]

        var phase = 0
        if !downs.isEmpty {
            var counts = [0, 0, 0, 0]
            for d in downs {
                var best = 0
                var bd = Int.max
                for k in 0..<beats.count {
                    let dd = abs(beats[k] - d)
                    if dd < bd {
                        bd = dd
                        best = k
                    }
                }
                counts[best % 4] += 1
            }
            for p in 1..<4 where counts[p] > counts[phase] { phase = p }
        }

        var rows = [Float](repeating: 0, count: nb * inDim)
        for k in 0..<nb {
            let f = min(max(beats[k], 0), frames - 1)
            let o = k * inDim
            rows.replaceSubrange(o..<(o + 128), with: latent[(f * 128)..<(f * 128 + 128)])
            rows.replaceSubrange((o + 128)..<(o + 132), with: stem[(f * 4)..<(f * 4 + 4)])

            let scOff = f * 8
            var mx = sectionL[scOff]
            for s in 1..<8 { mx = max(mx, sectionL[scOff + s]) }
            var sum: Float = 0
            for s in 0..<8 {
                let e = expf(sectionL[scOff + s] - mx)
                rows[o + 132 + s] = e
                sum += e
            }
            let denom = max(1e-8, sum)
            for s in 0..<8 { rows[o + 132 + s] /= denom }

            let dOff = f * 3
            for s in 0..<3 { rows[o + 140 + s] = sigmoid(dropL[dOff + s]) }

            let loPhr = max(0, f - 3)
            let hiPhr = min(frames, f + 4)
            var pm: Float = 0
            for i in loPhr..<hiPhr { pm = max(pm, phrP[i]) }
            rows[o + 143] = pm

            rows[o + 144] = mood[f * 2]
            rows[o + 145] = mood[f * 2 + 1]
            rows[o + 146 + (((k - phase) % 4) + 4) % 4] = 1
            rows[o + 150] = 1
        }

        let bpm = LiquidMixAnalyzer.normalizeDjBpm(60.0 * fps / max(1.0, med))
        let n = min(steps, nb)
        var seqOut = [Float](repeating: 0, count: steps * inDim)
        var seqIn = [Float](repeating: 0, count: steps * inDim)
        var tOut = [Double](repeating: .nan, count: steps)
        var tIn = [Double](repeating: .nan, count: steps)

        for j in 0..<n {
            let srcOut = (nb - n + j) * inDim
            let dstOut = (steps - n + j) * inDim
            seqOut.replaceSubrange(dstOut..<(dstOut + inDim), with: rows[srcOut..<(srcOut + inDim)])
            tOut[steps - n + j] = offsetSeconds + Double(beats[nb - n + j]) / fps

            let srcIn = j * inDim
            let dstIn = j * inDim
            seqIn.replaceSubrange(dstIn..<(dstIn + inDim), with: rows[srcIn..<(srcIn + inDim)])
            tIn[j] = offsetSeconds + Double(beats[j]) / fps
        }

        var kmax = 0
        for i in 1..<24 where keyL[i] > keyL[kmax] { kmax = i }
        var ksum = 0.0
        for i in 0..<24 { ksum += exp(Double(keyL[i] - keyL[kmax])) }

        let beatSec = beats.map { offsetSeconds + Double($0) / fps }
        let downSec = downs.map { offsetSeconds + Double($0) / fps }

        return LiquidMixTrackProfile(
            seqOut: seqOut,
            seqIn: seqIn,
            outStepTimes: tOut,
            inStepTimes: tIn,
            validBeats: n,
            bpm: bpm,
            keyIndex: kmax,
            keyProb: 1.0 / max(1e-8, ksum),
            beatTimes: beatSec,
            downbeatTimes: downSec
        )
    }

    private static func computeDeterministicPairSeed(
        bpmA: Double,
        keyA: Int,
        bpmB: Double,
        keyB: Int,
        historyCount: Int
    ) -> Int {
        var h: UInt32 = 2_166_136_261
        func mix(_ v: Int) {
            h ^= UInt32(bitPattern: Int32(truncatingIfNeeded: v))
            h = h &* 16_777_619
        }
        mix(Int(round(bpmA * 10)))
        mix(keyA)
        mix(Int(round(bpmB * 10)))
        mix(keyB)
        mix(historyCount)
        return Int(h & 0x7FFF_FFFF)
    }

    public static func selectDiverseStyle(
        styleLogits: [Float],
        recentStyles: [LiquidMixTransitionStyle]?,
        beatMatched: Bool,
        keyClash: Bool,
        outVocal: Float,
        inVocal: Float,
        pairSeed: Int,
        preferVocalOverBeat: Bool = false
    ) -> Int {
        guard !styleLogits.isEmpty else { return -1 }
        let limit = min(11, styleLogits.count)
        var allowed = [Bool](repeating: false, count: 11)
        for i in 0..<limit {
            if !beatMatched {
                allowed[i] = [2, 3, 4, 5, 6, 7].contains(i)
            } else {
                allowed[i] = !keyClash || [2, 4, 5, 6, 7, 8].contains(i)
            }
        }

        let probs = softmaxWithTemperature(styleLogits, temperature: 1.85)
        let rec = recentStyles ?? []
        let seed = pairSeed & 0x7FFF_FFFF
        var pick = -1
        var bestScore: Float = -1

        for i in 0..<limit {
            guard allowed[i] else { continue }
            var p = probs[i]
            if preferVocalOverBeat && beatMatched && !keyClash && outVocal >= 0.22 && i == 8 && p >= 0.12 {
                p *= 1.25
            }

            if let enumVal = LiquidMixTransitionStyle(rawValue: i + 1) {
                if let last = rec.last, last == enumVal {
                    let hasViableAlt = (0..<limit).contains { j in
                        j != i && allowed[j] && probs[j] >= 0.015
                    }
                    p *= hasViableAlt ? 0.05 : 0.45
                } else if rec.count > 1, rec[rec.count - 2] == enumVal {
                    p *= 0.25
                } else if rec.count > 2, rec[rec.count - 3] == enumVal {
                    p *= 0.55
                } else if rec.contains(enumVal) {
                    p *= 0.80
                }
            }

            let tieBreak: Float = 1e-4 * Float((seed + i * 31) % 97) / 97.0
            let candidate = p + tieBreak
            if candidate > bestScore {
                bestScore = candidate
                pick = i
            }
        }
        return pick
    }

    public static func pairContext(_ a: LiquidMixTrackProfile, _ b: LiquidMixTrackProfile) -> [Float] {
        var gap = 1.0
        if a.bpm > 0 && b.bpm > 0 {
            gap = Double.greatestFiniteMagnitude
            for m in [1.0, 2.0, 0.5] {
                gap = min(gap, abs(1.0 - a.bpm / (b.bpm * m)))
            }
        }
        let dist = camelotDistance(a.keyIndex, b.keyIndex)
        let voxA = meanSeqCol(a.seqOut, col: 128, from: steps - 16, to: steps)
        let voxB = meanSeqCol(b.seqIn, col: 128, from: 0, to: 16)
        let enAll = (meanSeqCol(a.seqOut, col: 129, from: 0, to: steps) + meanSeqCol(a.seqOut, col: 130, from: 0, to: steps)) / 2.0 + 1e-3
        let enTail = (meanSeqCol(a.seqOut, col: 129, from: steps - 8, to: steps) + meanSeqCol(a.seqOut, col: 130, from: steps - 8, to: steps)) / 2.0
        var firstVoc = b.validBeats
        for k in 0..<min(b.validBeats, steps) {
            if b.seqIn[k * inDim + 128] > 0.25 {
                firstVoc = k
                break
            }
        }
        let matched = gap <= 0.11
        var ctx = [Float](repeating: 0, count: 16)
        ctx[0] = Float(a.bpm / 140.0)
        ctx[1] = Float(b.bpm / 140.0)
        ctx[2] = Float(min(gap, 0.5) * 2.0)
        ctx[3] = gap <= 0.04 ? 1 : 0
        ctx[4] = Float(dist) / 6.0
        ctx[5] = dist <= 1 ? 1 : 0
        ctx[6] = a.keyIndex == b.keyIndex ? 1 : 0
        ctx[7] = (dist == 1 && (a.keyIndex % 12) == (b.keyIndex % 12)) ? 1 : 0
        ctx[8] = meanSeqCol(b.seqIn, col: 145, from: 0, to: 16) - meanSeqCol(a.seqOut, col: 145, from: steps - 16, to: steps)
        ctx[9] = voxA
        ctx[10] = voxB
        ctx[11] = min(1.5, enTail / enAll)
        ctx[12] = min(Float(firstVoc) / 4.0, 16.0) / 16.0
        ctx[13] = Float(a.validBeats) / 4.0 / 16.0
        ctx[14] = Float(b.validBeats) / 4.0 / 16.0
        ctx[15] = (matched && dist <= 2 && a.validBeats >= 32 && b.validBeats >= 32) ? 1 : 0
        return ctx
    }

    public static func camelotDistance(_ a: Int, _ b: Int) -> Int {
        if a == b { return 0 }
        let majA = a >= 12
        let majB = b >= 12
        let pa = a % 12
        let pb = b % 12
        let ring = min(((pa - pb) % 12 + 12) % 12, ((pb - pa) % 12 + 12) % 12)
        if majA == majB { return ring }
        return ring == 0 ? 1 : ring + 1
    }

    public static func computeHandoverFraction(_ curves: [Float]) -> Double {
        guard curves.count >= steps * channels else { return 0.50 }
        var vocStart = -1
        for i in stride(from: steps - 2, through: 1, by: -1) {
            let o = i * channels
            if curves[o + 11] >= 0.50 && curves[o + 10] <= 0.25 {
                vocStart = i
            } else if vocStart > 0 {
                break
            }
        }
        if vocStart > 0 {
            return min(max(Double(vocStart) / Double(steps - 1), 0.12), 0.90)
        }
        var bassStart = -1
        for i in stride(from: steps - 2, through: 1, by: -1) {
            let o = i * channels
            if curves[o + 3] >= 0.50 && curves[o + 0] <= 0.50 {
                bassStart = i
            } else if bassStart > 0 {
                break
            }
        }
        if bassStart > 0 {
            return min(max(Double(bassStart) / Double(steps - 1), 0.12), 0.90)
        }
        return 0.50
    }

    public static func hasValidNeuralCrossover(_ rawCurves: [Float]) -> Bool {
        guard rawCurves.count >= steps * channels else { return false }
        for i in 0..<(steps * channels) {
            if !rawCurves[i].isFinite { return false }
        }
        var loMin = Float.greatestFiniteMagnitude
        var liMax = -Float.greatestFiniteMagnitude
        var vocOutMin = Float.greatestFiniteMagnitude
        var vocInMax = -Float.greatestFiniteMagnitude
        for i in 6..<(steps - 6) {
            let o = i * channels
            loMin = min(loMin, rawCurves[o + 0])
            liMax = max(liMax, rawCurves[o + 3])
            vocOutMin = min(vocOutMin, rawCurves[o + 10])
            vocInMax = max(vocInMax, rawCurves[o + 11])
        }
        return loMin <= 0.25 && liMax >= 0.75 && vocOutMin <= 0.25 && vocInMax >= 0.75
    }

    public static func isUsableNeuralCurve(_ rawCurves: [Float]) -> Bool {
        guard hasValidNeuralCrossover(rawCurves) else { return false }
        var loRunningMin: Float = 1
        var liRunningMax: Float = 0
        for i in 2..<(steps - 2) {
            let o = i * channels
            let lo = min(max(rawCurves[o + 0], 0), 1)
            let li = min(max(rawCurves[o + 3], 0), 1)
            if lo - loRunningMin > 0.45 || liRunningMax - li > 0.45 {
                return false
            }
            loRunningMin = min(loRunningMin, lo)
            liRunningMax = max(liRunningMax, li)
        }
        return true
    }

    public static func shapeDjMixerCurves(
        rawCurves: [Float],
        style: LiquidMixTransitionStyle,
        beatMatched: Bool,
        keyClash: Bool,
        outVocal: Float,
        inVocal: Float,
        vocSwitchT: Double,
        syncedLyricVocInT: Double? = nil,
        incomingDropT: Double? = nil
    ) -> [Float] {
        var c = [Float](repeating: 0, count: steps * channels)
        if !rawCurves.isEmpty {
            let copyCount = min(rawCurves.count, c.count)
            c.replaceSubrange(0..<copyCount, with: rawCurves[0..<copyCount])
        }

        if hasValidNeuralCrossover(rawCurves) {
            for i in 0..<(steps * channels) {
                c[i] = c[i].isFinite ? min(max(c[i], 0), 1) : 0
            }

            let safeVocSwT = vocSwitchT.isFinite ? vocSwitchT : 0.5
            var modelSw = min(max(Int(round(min(max(safeVocSwT, 0.08), 0.90) * Double(steps - 1))), 4), steps - 4)
            for i in 2..<(steps - 2) {
                let o = i * channels
                if c[o + 11] >= c[o + 10] {
                    modelSw = i
                    break
                }
            }
            if !isUsableNeuralCurve(rawCurves) {
                repairNeuralBassZigZagInPlace(&c, sw: modelSw)
            }
            if syncedLyricVocInT != nil {
                modelSw = applyMaxVocalInTarget(&c, currentSw: modelSw, maxVocInT: syncedLyricVocInT, beatMatched: beatMatched, keyClash: keyClash, style: style)
            }
            if style == .tapeStopDrop || style == .quickDropCut {
                let dtLock = (incomingDropT?.isFinite == true) ? incomingDropT! : Double(modelSw) / Double(steps - 1)
                let dropLockStep = min(max(Int(round(dtLock * Double(steps - 1))), 16), 44)
                alignDropImpactToExactStep(&c, dropStep: dropLockStep, allowDualInstFusion: beatMatched && !keyClash && style == .quickDropCut, isTapeStop: style == .tapeStopDrop, beatMatched: beatMatched)
            }
            enforceNeuralSafetyInvariants(&c, sw: modelSw)
            enforceConstantEnergyFloor(&c, sw: modelSw, allowBriefDip: style == .quickDropCut || style == .tapeStopDrop)
            return c
        }

        let safeSwT = vocSwitchT.isFinite ? vocSwitchT : 0.5
        var sw = min(max(Int(round(min(max(safeSwT, 0.05), 0.90) * Double(steps - 1))), 22), 52)
        let isReverse = style == .mashupReverseOverBeat || (outVocal < 0.22 && inVocal >= 0.28)

        for i in 0..<steps {
            let o = i * channels
            let rawEcho = min(max(c[o + 12], 0), 1)
            let rawLpfOut = min(max(c[o + 7], 0), 1)
            let rawGate = min(max(c[o + 14], 0), 1)
            let rawRev = min(max(c[o + 15], 0), 1)

            var lo: Float = 1, mo: Float = 1, ho: Float = 1
            var li: Float = 0, mi: Float = 0, hi: Float = 0
            var hpfOut: Float = 0, lpfOut: Float = 1, hpfIn: Float = 0
            let lpfIn: Float = 1
            var vocOut: Float = 1, vocIn: Float = 0
            var echoOut: Float = 0, vocEcho: Float = 0, rev: Float = 0
            var gate: Float = style == .rhythmicBeatGate
                ? max(rawGate, (i >= 6 && i <= sw - 2) ? 0.88 * cosRamp(i, 6, 12) * (1 - cosRamp(i, max(16, sw - 6), sw - 1)) : 0)
                : rawGate * 0.25

            if style == .tapeStopDrop {
                sw = 29
                let brakeDrop = cosRamp(i, 28, 31)
                lo = 1 - brakeDrop
                mo = 1 - brakeDrop
                ho = 1 - brakeDrop
                hpfOut = 0
                lpfOut = 1
                li = cosRamp(i, 28, 31)
                mi = 0.25 * cosRamp(i, 8, 26) + 0.75 * cosRamp(i, 28, 31)
                hi = 0.35 * cosRamp(i, 4, 22) + 0.65 * cosRamp(i, 28, 31)
                hpfIn = 0.30 * cosRamp(i, 4, 10) * (1 - cosRamp(i, 26, 30))
                vocOut = i <= 27 ? 1 : (i == 28 ? 0.42 : 0)
                vocIn = i <= 29 ? 0 : cosRamp(i, 29, 33)
                vocEcho = (i >= 20 && i <= 48) ? 0.86 * cosRamp(i, 20, 27) * (1 - cosRamp(i, 30, 48)) : 0
                echoOut = (i >= 20 && i <= 50) ? 0.72 * cosRamp(i, 20, 28) * (1 - cosRamp(i, 30, 50)) : 0
                rev = min(max(0.36 * sinf(.pi * cosRamp(i, 20, 48)), 0), 1)
            } else if style == .quickDropCut {
                sw = 31
                let drop = cosRamp(i, 29, 33)
                lo = 1 - cosRamp(i, 8, 22)
                mo = min(max(1 - 0.16 * cosRamp(i, 12, 28) - 0.84 * drop, 0), 1)
                ho = min(max(1 - 0.14 * cosRamp(i, 12, 28) - 0.86 * drop, 0), 1)
                hpfOut = 0.42 * cosRamp(i, 8, 27)
                lpfOut = 1 - 0.25 * drop
                li = cosRamp(i, 29, 32)
                mi = 0.30 * cosRamp(i, 12, 28) + 0.70 * cosRamp(i, 29, 33)
                hi = 0.44 * cosRamp(i, 8, 24) + 0.56 * cosRamp(i, 29, 33)
                hpfIn = 0.28 * cosRamp(i, 6, 12) * (1 - cosRamp(i, 27, 32))
                vocOut = i <= 30 ? 1 : (i == 31 ? 0.36 : 0)
                vocIn = i <= 31 ? 0 : cosRamp(i, 31, 35)
                vocEcho = (i >= 18 && i <= 44) ? 0.88 * cosRamp(i, 18, 30) * (1 - cosRamp(i, 32, 44)) : 0
                echoOut = (i >= 14 && i <= 48) ? 0.68 * cosRamp(i, 14, 30) * (1 - cosRamp(i, 32, 48)) : 0
                rev = min(max(0.40 * sinf(.pi * cosRamp(i, 16, 48)), 0), 1)
            } else if style == .rhythmicBeatGate {
                sw = min(max(Int(round(min(max(vocSwitchT, 0.54), 0.72) * Double(steps - 1))), 34), 46)
                let gateDrop = 14
                gate = (i >= 4 && i <= gateDrop + 1) ? 0.88 * cosRamp(i, 4, 9) * (1 - cosRamp(i, gateDrop - 1, gateDrop + 2)) : 0
                let teaseIn = cosRamp(i, 2, 10)
                let dropRamp = cosRamp(i, gateDrop, gateDrop + 3)
                lo = 1 - cosRamp(i, 9, gateDrop - 1)
                li = dropRamp
                mo = min(max(1 - cosRamp(i, 7, gateDrop + 1), 0), 1)
                ho = min(max(1 - cosRamp(i, 7, gateDrop + 1), 0), 1)
                mi = 0.34 * teaseIn * (1 - dropRamp) + (0.86 + 0.14 * cosRamp(i, sw, sw + 4)) * dropRamp
                hi = 0.50 * teaseIn * (1 - dropRamp) + (0.94 + 0.06 * cosRamp(i, sw, sw + 4)) * dropRamp
                hpfOut = 0.58 * cosRamp(i, 5, gateDrop) * (1 - cosRamp(i, gateDrop + 1, gateDrop + 5))
                lpfOut = 1 - 0.20 * cosRamp(i, 10, gateDrop + 2)
                hpfIn = 0.38 * teaseIn * (1 - dropRamp)
                vocOut = i <= sw - 3 ? 1 : (i == sw - 2 ? 0.62 : (i == sw - 1 ? 0.22 : 0))
                vocIn = i <= sw ? 0 : cosRamp(i, sw, sw + 4)
                let gateBell = sinf(.pi * cosRamp(i, 4, sw + 3))
                vocEcho = max(0.40 * gateBell, (i >= sw - 8 && i <= sw + 2) ? 0.78 * sinf(.pi * cosRamp(i, sw - 8, sw + 3)) : 0)
                echoOut = 0.46 * gateBell
                rev = 0.34 * gateBell
            } else if isReverse {
                vocOut = i <= 1 ? 1 : (i == 2 ? 0.48 : 0)
                vocIn = cosRamp(i, 4, 9)
                vocEcho = (i >= 1 && i <= 5) ? (i >= 3 ? 0.86 : 0.76) : 0
                if beatMatched && !keyClash {
                    let drop = cosRamp(i, 31, 38)
                    lo = 1 - drop
                    li = cosRamp(i, 32, 38)
                    mo = min(max(0.86 * (1 - drop), 0), 1)
                    ho = min(max(0.90 * (1 - drop), 0), 1)
                    mi = 0.16 * cosRamp(i, 16, 30) + 0.84 * cosRamp(i, 32, 38)
                    hi = 0.20 * cosRamp(i, 12, 30) + 0.80 * cosRamp(i, 32, 38)
                    hpfOut = 0.62 * cosRamp(i, 28, 38)
                    lpfOut = 1 - 0.38 * cosRamp(i, 30, 42)
                    hpfIn = 0.45 * cosRamp(i, 10, 20) * (1 - cosRamp(i, 30, 36))
                    echoOut = 0.54 * sinf(.pi * cosRamp(i, 24, 46))
                    rev = min(max(0.42 * sinf(.pi * cosRamp(i, 22, 48)), 0), 1)
                } else {
                    lo = 1 - cosRamp(i, 4, 18)
                    li = cosRamp(i, 20, 30)
                    ho = 1 - 0.70 * cosRamp(i, 4, 22) - 0.30 * cosRamp(i, 22, 34)
                    hi = cosRamp(i, 3, 18)
                    mo = min(max(1 - 0.75 * cosRamp(i, 4, 22) - 0.25 * cosRamp(i, 22, 34), 0), 1)
                    mi = 0.50 * cosRamp(i, 8, 22) + 0.50 * cosRamp(i, 22, 32)
                    hpfOut = 0.54 * cosRamp(i, 14, 30)
                    lpfOut = 1 - 0.52 * cosRamp(i, 14, 32)
                    echoOut = 0.46 * sinf(.pi * cosRamp(i, 12, 36))
                    rev = min(max(0.48 * sinf(.pi * cosRamp(i, 10, 38)), 0), 1)
                }
            } else if beatMatched {
                sw = keyClash
                    ? min(max(Int(round(min(max(vocSwitchT, 0.50), 0.66) * Double(steps - 1))), 32), 42)
                    : min(max(Int(round(min(max(vocSwitchT, 0.54), 0.78) * Double(steps - 1))), 34), 48)
                let dropStep = incomingDropT.flatMap { $0.isFinite ? min(max(Int(round($0 * Double(steps - 1))), 10), max(12, sw - 14)) : nil }
                    ?? (style == .mashupVocalOverBeat ? min(max(15, 12), max(14, sw - 16)) : (keyClash ? 13 : 14))
                let cliffStart = max(3, dropStep - 4)
                let cliffEnd = max(cliffStart + 2, dropStep - 1)
                let dropRamp = cosRamp(i, dropStep - 1, dropStep + 1)
                let teaseIn = cosRamp(i, 2, min(6, cliffStart + 2))
                lo = 1 - cosRamp(i, cliffStart, cliffEnd)
                li = dropRamp
                hpfIn = 0.36 * teaseIn * (1 - dropRamp)
                hi = 0.56 * teaseIn * (1 - dropRamp) + dropRamp
                mi = 0.34 * teaseIn * (1 - dropRamp) + (0.86 + 0.14 * cosRamp(i, sw, sw + 4)) * dropRamp

                let instCutStart = max(2, dropStep - 3)
                let instCutEnd = min(steps - 6, dropStep + 2)
                let cutA = cosRamp(i, instCutStart, instCutEnd)
                ho = min(max((1 - 0.16 * teaseIn) * (1 - cutA), 0), 1)
                mo = min(max((1 - 0.20 * teaseIn) * (1 - cutA), 0), 1)
                hpfOut = 0.46 * cosRamp(i, cliffStart, instCutEnd)
                lpfOut = (style == .filterEchoSweep || style == .mashupStemBridge)
                    ? min(rawLpfOut, 1 - 0.45 * cosRamp(i, cliffStart, instCutEnd))
                    : 1 - 0.20 * cosRamp(i, cliffStart, instCutEnd)
                vocOut = i <= sw - 3 ? 1 : (i == sw - 2 ? 0.62 : (i == sw - 1 ? 0.22 : 0))
                vocIn = i <= sw ? 0 : cosRamp(i, sw, sw + 4)
                let bmBell = sinf(.pi * cosRamp(i, 4, sw + 3))
                vocEcho = max(0.36 * bmBell, (i >= sw - 8 && i <= sw + 2) ? 0.76 * sinf(.pi * cosRamp(i, sw - 8, sw + 3)) : 0)
                echoOut = max(rawEcho, 0.40 * bmBell)
                rev = max(rawRev, ((style == .filterEchoSweep || style == .atmosphericEchoFade) ? 0.44 : 0.28) * bmBell)
            } else if style == .atmosphericEchoFade {
                sw = min(max(Int(round(min(max(vocSwitchT, 0.54), 0.72) * Double(steps - 1))), 34), 46)
                let teaseIn = cosRamp(i, 2, 10)
                let dropRamp = cosRamp(i, 14, 17)
                lo = 1 - cosRamp(i, 8, 13)
                li = dropRamp
                mo = 1 - cosRamp(i, 6, 15)
                ho = 1 - cosRamp(i, 6, 15)
                mi = 0.34 * teaseIn * (1 - dropRamp) + (0.86 + 0.14 * cosRamp(i, sw, sw + 4)) * dropRamp
                hi = 0.48 * teaseIn * (1 - dropRamp) + (0.94 + 0.06 * cosRamp(i, sw, sw + 4)) * dropRamp
                hpfOut = 0.22 * cosRamp(i, 8, 15)
                lpfOut = min(max(1 - 0.78 * cosRamp(i, 4, 15), 0.22), 1)
                let localLpfIn = min(max(0.45 + 0.55 * cosRamp(i, 6, 17), 0.45), 1)
                c[o + 9] = localLpfIn
                vocOut = i <= sw - 3 ? 1 : (i == sw - 2 ? 0.62 : (i == sw - 1 ? 0.22 : 0))
                vocIn = i <= sw ? 0 : cosRamp(i, sw, sw + 4)
                let atmoBell = sinf(.pi * cosRamp(i, 4, sw + 4))
                vocEcho = max(0.46 * atmoBell, (i >= sw - 8 && i <= sw + 3) ? 0.82 * sinf(.pi * cosRamp(i, sw - 8, sw + 4)) : 0)
                echoOut = max(rawEcho, 0.52 * atmoBell)
                rev = min(max(max(rawRev, 0.64 * atmoBell), 0), 1)
                c[o + 0] = lo; c[o + 1] = mo; c[o + 2] = ho; c[o + 3] = li; c[o + 4] = mi; c[o + 5] = hi
                c[o + 6] = hpfOut; c[o + 7] = lpfOut; c[o + 8] = hpfIn
                c[o + 10] = vocOut; c[o + 11] = vocIn; c[o + 12] = echoOut; c[o + 13] = vocEcho; c[o + 14] = gate; c[o + 15] = rev
                continue
            } else {
                sw = min(max(Int(round(min(max(vocSwitchT, 0.54), 0.72) * Double(steps - 1))), 34), 46)
                let teaseIn = cosRamp(i, 2, 10)
                let dropRamp = cosRamp(i, 14, 17)
                lo = 1 - cosRamp(i, 8, 13)
                li = dropRamp
                mo = 1 - cosRamp(i, 7, 15)
                ho = 1 - cosRamp(i, 7, 15)
                mi = 0.34 * teaseIn * (1 - dropRamp) + (0.86 + 0.14 * cosRamp(i, sw, sw + 4)) * dropRamp
                hi = 0.50 * teaseIn * (1 - dropRamp) + (0.94 + 0.06 * cosRamp(i, sw, sw + 4)) * dropRamp
                hpfOut = 0.78 * cosRamp(i, 4, 14) * (1 - cosRamp(i, 16, 20))
                lpfOut = 1 - 0.18 * cosRamp(i, 10, 16)
                hpfIn = 0.42 * teaseIn * (1 - dropRamp)
                vocOut = i <= sw - 3 ? 1 : (i == sw - 2 ? 0.62 : (i == sw - 1 ? 0.22 : 0))
                vocIn = i <= sw ? 0 : cosRamp(i, sw, sw + 4)
                let sweepBell = sinf(.pi * cosRamp(i, 4, sw + 4))
                vocEcho = max(0.44 * sweepBell, (i >= sw - 8 && i <= sw + 3) ? 0.80 * sinf(.pi * cosRamp(i, sw - 8, sw + 4)) : 0)
                echoOut = max(rawEcho, 0.52 * sweepBell)
                rev = min(max(max(rawRev, 0.42 * sweepBell), 0), 1)
            }

            c[o + 0] = lo; c[o + 1] = mo; c[o + 2] = ho
            c[o + 3] = li; c[o + 4] = mi; c[o + 5] = hi
            c[o + 6] = hpfOut; c[o + 7] = lpfOut
            c[o + 8] = hpfIn; c[o + 9] = lpfIn
            c[o + 10] = vocOut; c[o + 11] = vocIn
            c[o + 12] = echoOut; c[o + 13] = vocEcho
            c[o + 14] = gate; c[o + 15] = rev
        }

        sw = applyMaxVocalInTarget(&c, currentSw: sw, maxVocInT: syncedLyricVocInT, beatMatched: beatMatched, keyClash: keyClash, style: style)
        if style == .tapeStopDrop || style == .quickDropCut {
            let dtFb = (incomingDropT?.isFinite == true) ? incomingDropT! : Double(sw) / Double(steps - 1)
            let fbDropStep = min(max(Int(round(dtFb * Double(steps - 1))), 16), 44)
            alignDropImpactToExactStep(&c, dropStep: fbDropStep, allowDualInstFusion: beatMatched && !keyClash && style == .quickDropCut, isTapeStop: style == .tapeStopDrop, beatMatched: beatMatched)
        }
        enforceSafetyPinsAndPhase3Clean(&c, sw: sw, beatMatched: beatMatched, keyClash: keyClash)
        enforceConstantEnergyFloor(&c, sw: sw, allowBriefDip: style == .quickDropCut || style == .tapeStopDrop)
        return c
    }

    private static func alignDropImpactToExactStep(
        _ c: inout [Float],
        dropStep rawDropStep: Int,
        allowDualInstFusion: Bool,
        isTapeStop: Bool,
        beatMatched: Bool
    ) {
        let dropStep = min(max(rawDropStep, 16), 44)
        let fuseEnd = min(steps - 5, dropStep + (allowDualInstFusion ? 11 : 6))
        for i in 0..<steps {
            let o = i * channels
            if i <= dropStep - 2 {
                let tease = cosRamp(i, beatMatched ? 3 : max(3, dropStep - 9), max(5, dropStep - 2))
                c[o + 0] = max(c[o + 0], 0.86)
                c[o + 1] = max(c[o + 1], 0.90)
                c[o + 2] = max(c[o + 2], 0.92)
                c[o + 3] = beatMatched ? min(c[o + 3], 0.22) : 0
                if beatMatched {
                    c[o + 4] = max(c[o + 4], (allowDualInstFusion ? 0.48 : 0.36) * tease)
                    c[o + 5] = max(c[o + 5], (allowDualInstFusion ? 0.58 : 0.46) * tease)
                } else {
                    c[o + 4] = min(c[o + 4], 0.28 * tease)
                    c[o + 5] = min(c[o + 5], 0.36 * tease)
                    c[o + 8] = max(c[o + 8], 0.68 * (1 - tease))
                }
            } else if i == dropStep - 1 {
                c[o + 3] = beatMatched ? min(max(c[o + 3], 0.30), 0.52) : min(c[o + 3], 0.14)
                c[o + 4] = max(c[o + 4], beatMatched ? 0.62 : 0.42)
                c[o + 5] = max(c[o + 5], beatMatched ? 0.72 : 0.50)
            } else {
                let slam = cosRamp(i, dropStep - 1, min(steps - 2, dropStep + 1))
                let tail = 1 - cosRamp(i, dropStep, fuseEnd)
                c[o + 3] = max(c[o + 3], 0.88 + 0.12 * slam)
                c[o + 4] = max(c[o + 4], 0.92 + 0.08 * slam)
                c[o + 5] = max(c[o + 5], 0.95 + 0.05 * slam)
                c[o + 8] = min(c[o + 8], 0.12 * (1 - slam))
                if isTapeStop {
                    c[o + 0] = min(c[o + 0], i >= dropStep + 1 ? 0.02 : 0.12)
                    c[o + 1] = min(c[o + 1], i >= dropStep + 1 ? 0.06 : 0.22)
                    c[o + 2] = min(c[o + 2], i >= dropStep + 1 ? 0.08 : 0.26)
                } else if allowDualInstFusion {
                    c[o + 0] = min(c[o + 0], 0.44 * (1 - cosRamp(i, dropStep, min(fuseEnd, dropStep + 7))))
                    c[o + 1] = min(max(max(c[o + 1], 0.54 * tail), 0), 1)
                    c[o + 2] = min(max(max(c[o + 2], 0.62 * tail), 0), 1)
                    c[o + 6] = max(c[o + 6], 0.32)
                } else {
                    c[o + 0] = i >= dropStep + 2 ? min(c[o + 0], 0.08) : min(c[o + 0], 0.42 * tail)
                    c[o + 1] = max(c[o + 1] * (0.35 + 0.65 * tail), 0.72 * tail)
                    c[o + 2] = max(c[o + 2] * (0.35 + 0.65 * tail), 0.76 * tail)
                }
            }
        }
    }

    private static func enforceConstantEnergyFloor(_ c: inout [Float], sw: Int, allowBriefDip: Bool) {
        var bassSw = min(max(sw, 8), steps - 6)
        for i in 4..<(steps - 4) {
            let o = i * channels
            if c[o + 3] >= c[o + 0] {
                bassSw = i
                break
            }
        }
        for i in 0..<steps {
            if allowBriefDip && i == sw - 1 { continue }
            let o = i * channels
            let lo = c[o + 0], mo = c[o + 1], ho = c[o + 2]
            let li = c[o + 3], mi = c[o + 4], hi = c[o + 5]
            if i < bassSw {
                if mo * mo + mi * mi < 0.86 {
                    c[o + 1] = min(max(max(mo, sqrtf(max(0, 0.86 - mi * mi))), 0), 1)
                }
                if ho * ho + hi * hi < 0.82 {
                    c[o + 2] = min(max(max(ho, sqrtf(max(0, 0.82 - hi * hi))), 0), 1)
                }
                if i != bassSw - 1 && lo * lo + li * li < 0.78 && li < 0.52 {
                    c[o + 0] = min(max(max(lo, max(0.84, sqrtf(max(0, 0.78 - li * li)))), 0), 1)
                }
            } else {
                if mo * mo + mi * mi < 0.86 {
                    c[o + 4] = min(max(max(mi, sqrtf(max(0, 0.86 - mo * mo))), 0), 1)
                }
                if ho * ho + hi * hi < 0.82 {
                    c[o + 5] = min(max(max(hi, sqrtf(max(0, 0.82 - ho * ho))), 0), 1)
                }
                if lo * lo + li * li < 0.80 {
                    c[o + 3] = min(max(max(li, sqrtf(max(0, 0.80 - lo * lo))), 0), 1)
                }
            }
            if c[o + 1] < 0.22 && c[o + 4] < 0.22 { c[o + 4] = max(c[o + 4], 0.88) }
        }
    }

    // MARK: - Helpers

    private static func detectIncomingIntroStructure(
        _ li: LiquidMixTrackProfile,
        inLyrics: LiquidMixLyricCues?
    ) -> (hasTease: Bool, dropStep: Int, dropSeconds: Double) {
        let limit = min(li.validBeats, steps)
        guard limit >= 10 else { return (false, -1, -1.0) }
        for k in 4..<limit {
            guard isDownbeat(li.seqIn, step: k), !li.inStepTimes[k].isNaN else { continue }
            let o = k * inDim
            let curBass = li.seqIn[o + 130]
            let curDrop = max(li.seqIn[o + 140], max(li.seqIn[o + 141], li.seqIn[o + 142]))
            let dropScore = curDrop + 0.45 * li.seqIn[o + 135] + 0.25 * li.seqIn[o + 134]
            var priorBassSum: Float = 0
            var priorHarmSum: Float = 0
            var priorCnt = 0
            for p in max(0, k - 8)..<k {
                let po = p * inDim
                if li.seqIn[po + 150] <= 0.5 { continue }
                priorBassSum += li.seqIn[po + 130]
                priorHarmSum += li.seqIn[po + 131]
                priorCnt += 1
            }
            guard priorCnt >= 4 else { continue }
            let priorBass = priorBassSum / Float(priorCnt)
            let priorHarm = priorHarmSum / Float(priorCnt)
            if (priorBass < 0.26 && curBass >= priorBass + 0.16) || dropScore >= 0.48 {
                let hasLyricHook = (inLyrics?.firstHookStartSeconds ?? -1) >= 0.0 && (inLyrics?.firstHookStartSeconds ?? -1) < 12.0
                let hasTease = k >= 8 && (priorHarm >= 0.14 || hasLyricHook)
                return (hasTease, k, li.inStepTimes[k])
            }
        }
        return (false, -1, -1.0)
    }

    public static func snapVocSwitchToPhrasePause(
        _ lo: LiquidMixTrackProfile,
        blendStartSec: Double,
        blendDurationSec: Double,
        targetT: Double,
        minT: Double,
        maxT: Double,
        outLyrics: LiquidMixLyricCues? = nil
    ) -> Double {
        let dur = max(0.5, blendDurationSec)
        if let outLyrics, outLyrics.hasSyncedLyrics {
            var bestLyrT = -1.0
            var bestLyrDist = Double.greatestFiniteMagnitude
            for gap in outLyrics.vocalGaps {
                let gT = (gap.startSec - blendStartSec) / dur
                if gT >= minT && gT <= maxT {
                    let d = abs(gT - targetT)
                    if d < bestLyrDist {
                        bestLyrDist = d
                        bestLyrT = gT
                    }
                }
            }
            let endT = (outLyrics.estimatedLastSungEndSeconds - blendStartSec) / dur
            if endT >= minT && endT <= maxT && abs(endT - targetT) < bestLyrDist {
                bestLyrT = endT
            }
            if bestLyrT >= minT && bestLyrT <= maxT {
                return bestLyrT
            }
        }

        var bestT = targetT
        var bestCost = Float.greatestFiniteMagnitude
        var bestVoc: Float = 1
        var vocAtTarget: Float = 1
        var closestDist = Double.greatestFiniteMagnitude

        for k in 0..<steps {
            let o = k * inDim
            if lo.seqOut[o + 150] <= 0.5 { continue }
            let tSec = lo.outStepTimes[k]
            if tSec.isNaN { continue }
            let vocAt = lo.seqOut[o + 128]
            let vocNext = (k + 1 < steps && lo.seqOut[(k + 1) * inDim + 150] > 0.5)
                ? lo.seqOut[(k + 1) * inDim + 128]
                : vocAt
            let vocWindow = 0.65 * vocAt + 0.35 * vocNext
            let stepT = (tSec - blendStartSec) / dur
            let d = abs(stepT - targetT)
            if d < closestDist {
                closestDist = d
                vocAtTarget = vocWindow
            }
            if stepT < minT || stepT > maxT { continue }
            let phrPeak = lo.seqOut[o + 143]
            let cost = vocWindow + 0.35 * Float(d) - 0.25 * phrPeak + (isDownbeat(lo.seqOut, step: k) ? -0.06 : 0)
            if cost < bestCost {
                bestCost = cost
                bestT = stepT
                bestVoc = vocWindow
            }
        }
        return (bestCost < Float.greatestFiniteMagnitude && (bestVoc < 0.25 || bestVoc + 0.12 < vocAtTarget)) ? bestT : targetT
    }

    private static func repairNeuralBassZigZagInPlace(_ c: inout [Float], sw: Int) {
        let last = (steps - 1) * channels
        c[last + 0] = 0
        c[last + 3] = 1
        var p3Start = -1
        for i in stride(from: steps - 2, through: max(4, sw), by: -1) {
            let o = i * channels
            if c[o + 11] >= 0.85 && c[o + 10] <= 0.05 && c[o + 3] >= 0.85 {
                p3Start = i
            } else if p3Start > 0 {
                break
            }
        }
        if p3Start > 0 {
            let p3End = min(steps - 1, p3Start + 4)
            for i in p3Start..<steps {
                let o = i * channels
                let p3 = cosRamp(i, p3Start, p3End)
                c[o + 0] *= (1 - p3)
                c[o + 3] += (1 - c[o + 3]) * p3
            }
        }
        for i in stride(from: steps - 2, through: 0, by: -1) {
            let o = i * channels
            let nxt = (i + 1) * channels
            c[o + 0] = max(c[o + 0], c[nxt + 0])
            c[o + 3] = min(c[o + 3], c[nxt + 3])
        }
        let loTmp = (0..<steps).map { c[$0 * channels + 0] }
        let liTmp = (0..<steps).map { c[$0 * channels + 3] }
        for i in 2..<(steps - 2) {
            c[i * channels + 0] = 0.25 * loTmp[i - 1] + 0.50 * loTmp[i] + 0.25 * loTmp[i + 1]
            c[i * channels + 3] = 0.25 * liTmp[i - 1] + 0.50 * liTmp[i] + 0.25 * liTmp[i + 1]
        }
        c[last + 0] = 0
        c[last + 3] = 1
        for i in stride(from: steps - 2, through: 0, by: -1) {
            let o = i * channels
            let nxt = (i + 1) * channels
            c[o + 0] = max(c[o + 0], c[nxt + 0])
            c[o + 3] = min(c[o + 3], c[nxt + 3])
        }
    }

    private static func enforceNeuralSafetyInvariants(_ c: inout [Float], sw: Int) {
        var p3Start = -1
        for i in stride(from: steps - 2, through: max(4, sw), by: -1) {
            let o = i * channels
            if c[o + 11] >= 0.85 && c[o + 10] <= 0.05 && c[o + 3] >= 0.85 {
                p3Start = i
            } else if p3Start > 0 {
                break
            }
        }
        if p3Start > 0 {
            let p3End = min(steps - 1, p3Start + 4)
            for i in p3Start..<steps {
                let o = i * channels
                let p3 = cosRamp(i, p3Start, p3End)
                let keepOut = 1 - p3
                c[o + 0] *= keepOut; c[o + 1] *= keepOut; c[o + 2] *= keepOut; c[o + 6] *= keepOut
                c[o + 7] += (1 - c[o + 7]) * p3; c[o + 8] *= keepOut; c[o + 10] *= keepOut
                c[o + 12] *= keepOut; c[o + 13] *= keepOut; c[o + 14] *= keepOut; c[o + 15] *= keepOut
                c[o + 3] += (1 - c[o + 3]) * p3; c[o + 4] += (1 - c[o + 4]) * p3
                c[o + 5] += (1 - c[o + 5]) * p3; c[o + 9] += (1 - c[o + 9]) * p3; c[o + 11] += (1 - c[o + 11]) * p3
            }
        }
        for i in 0..<steps {
            let o = i * channels
            var lo = c[o + 0], mo = c[o + 1], ho = c[o + 2], li = c[o + 3], mi = c[o + 4], hi = c[o + 5]
            var hpfOut = c[o + 6], lpfOut = c[o + 7], hpfIn = c[o + 8], lpfIn = c[o + 9]
            var vocOut = c[o + 10], vocIn = c[o + 11], echoOut = c[o + 12], vocEcho = c[o + 13], gate = c[o + 14], rev = c[o + 15]

            if i < 4 {
                let w = 0.5 * (1 + cosf(.pi * Float(i) / 4))
                lo = lo * (1 - w) + w; mo = mo * (1 - w) + w; ho = ho * (1 - w) + w
                li *= (1 - w); mi *= (1 - w); hi *= (1 - w); hpfOut *= (1 - w)
                lpfOut = lpfOut * (1 - w) + w; vocOut = vocOut * (1 - w) + w; vocIn *= (1 - w)
                echoOut *= (1 - w); vocEcho *= (1 - w); gate *= (1 - w); rev *= (1 - w)
            }
            if i > steps - 5 {
                let w = 0.5 * (1 + cosf(.pi * Float(steps - 1 - i) / 4))
                lo *= (1 - w); mo *= (1 - w); ho *= (1 - w)
                li = li * (1 - w) + w; mi = mi * (1 - w) + w; hi = hi * (1 - w) + w
                hpfIn *= (1 - w); lpfIn = lpfIn * (1 - w) + w; vocOut *= (1 - w); vocIn = vocIn * (1 - w) + w
                echoOut *= (1 - w); vocEcho *= (1 - w); gate *= (1 - w); rev *= (1 - w)
            }
            if vocOut > 0.04 && vocIn > 0.04 {
                if i <= sw {
                    vocIn = 0
                    if i >= sw - 3 { vocOut = min(vocOut, 1 - cosRamp(i, sw - 3, sw)) }
                } else {
                    vocOut = 0
                    if i <= sw + 4 { vocIn = min(vocIn, cosRamp(i, sw, sw + 4)) }
                }
            }
            let pw = lo * lo + li * li
            if pw > 1.02 {
                let s = sqrtf(1.02 / pw)
                lo *= s; li *= s
            }
            c[o + 0] = min(max(lo, 0), 1); c[o + 1] = min(max(mo, 0), 1); c[o + 2] = min(max(ho, 0), 1)
            c[o + 3] = min(max(li, 0), 1); c[o + 4] = min(max(mi, 0), 1); c[o + 5] = min(max(hi, 0), 1)
            c[o + 6] = min(max(hpfOut, 0), 1); c[o + 7] = min(max(lpfOut, 0), 1)
            c[o + 8] = min(max(hpfIn, 0), 1); c[o + 9] = min(max(lpfIn, 0), 1)
            c[o + 10] = min(max(vocOut, 0), 1); c[o + 11] = min(max(vocIn, 0), 1)
            c[o + 12] = min(max(echoOut, 0), 1); c[o + 13] = min(max(vocEcho, 0), 1)
            c[o + 14] = min(max(gate, 0), 1); c[o + 15] = min(max(rev, 0), 1)
        }
        c[0] = 1; c[1] = 1; c[2] = 1; c[3] = 0; c[4] = 0; c[5] = 0; c[6] = 0; c[7] = 1
        c[10] = 1; c[11] = 0; c[12] = 0; c[13] = 0; c[14] = 0; c[15] = 0
        let e = (steps - 1) * channels
        c[e + 0] = 0; c[e + 1] = 0; c[e + 2] = 0; c[e + 3] = 1; c[e + 4] = 1; c[e + 5] = 1
        c[e + 8] = 0; c[e + 9] = 1; c[e + 10] = 0; c[e + 11] = 1
        c[e + 12] = 0; c[e + 13] = 0; c[e + 14] = 0; c[e + 15] = 0
    }

    private static func enforceSafetyPinsAndPhase3Clean(
        _ c: inout [Float],
        sw: Int,
        beatMatched: Bool,
        keyClash: Bool
    ) {
        if !beatMatched {
            var beatPivot = -1
            for i in 4..<(steps - 6) {
                let o = i * channels
                if c[o + 3] >= c[o + 0] {
                    beatPivot = i
                    break
                }
            }
            if beatPivot < 0 {
                beatPivot = min(max(min(15, sw - 6), 6), steps - 8)
            }
            let fadePreEnd = max(4, beatPivot - 1)
            let washEnd = min(steps - 2, beatPivot + 4)
            for i in 1..<(steps - 2) {
                let o = i * channels
                if i < beatPivot {
                    let maxLi = i < beatPivot - 2 ? Float(0) : min(0.16, 0.08 / max(c[o + 0], 0.15))
                    c[o + 3] = min(c[o + 3], maxLi)
                    let maxMi = min(0.48, max(0.30, 1.15 - c[o + 1]))
                    let maxHi = min(0.60, max(0.38, 1.20 - c[o + 2]))
                    c[o + 4] = min(c[o + 4], maxMi)
                    c[o + 5] = min(c[o + 5], maxHi)
                    if c[o + 4] > 0.04 || c[o + 5] > 0.04 {
                        let preFilter = 0.42 * (1 - cosRamp(i, max(2, fadePreEnd - 4), beatPivot))
                        c[o + 8] = max(c[o + 8], preFilter)
                    }
                } else {
                    let maxLo = i >= beatPivot + 2 ? Float(0) : min(0.16, 0.08 / max(c[o + 3], 0.15))
                    c[o + 0] = min(c[o + 0], maxLo)
                    let washOut = 1 - cosRamp(i, max(2, beatPivot - 1), washEnd)
                    c[o + 1] = min(c[o + 1], min(washOut, max(0, 1.12 - c[o + 4])))
                    c[o + 2] = min(c[o + 2], washOut)
                }
            }
        }
        enforceNeuralSafetyInvariants(&c, sw: sw)
        for i in 0..<steps {
            let o = i * channels
            var lo = c[o + 0], mo = c[o + 1], ho = c[o + 2], li = c[o + 3], mi = c[o + 4], hi = c[o + 5]
            let bassSum = lo + li
            if bassSum > 1.08 {
                let bs = 1.08 / bassSum
                lo *= bs; li *= bs
            }
            let pw = lo * lo + li * li
            if pw > 1.0 {
                let s = sqrtf(1.0 / pw)
                lo *= s; li *= s
            }
            let midCap: Float = (!beatMatched || keyClash) ? 1.15 : 1.25
            if mo + mi > midCap {
                let ms = midCap / (mo + mi)
                mo *= ms; mi *= ms
            }
            let highCap: Float = (!beatMatched || keyClash) ? 1.20 : 1.28
            if ho + hi > highCap {
                let hs = highCap / (ho + hi)
                ho *= hs; hi *= hs
            }
            c[o + 0] = lo; c[o + 1] = mo; c[o + 2] = ho
            c[o + 3] = li; c[o + 4] = mi; c[o + 5] = hi
        }
    }

    private static func applyMaxVocalInTarget(
        _ c: inout [Float],
        currentSw: Int,
        maxVocInT: Double?,
        beatMatched: Bool,
        keyClash: Bool,
        style: LiquidMixTransitionStyle
    ) -> Int {
        guard let targetT = maxVocInT, targetT.isFinite else { return currentSw }
        let lyrSw = min(max(Int(round(targetT * Double(steps - 1))), 6), steps - 6)
        if lyrSw >= currentSw - 3 { return currentSw }

        let fadeStart = max(2, lyrSw - 3)
        let echoStart = max(1, lyrSw - 4)
        let echoEnd = min(steps - 4, lyrSw + 4)
        let syncRhythm = !beatMatched || keyClash || style != .mashupReverseOverBeat
        let beatDone = min(steps - 4, lyrSw + 2)
        let instTail = min(steps - 3, lyrSw + 5)

        for i in echoStart..<(steps - 1) {
            let o = i * channels
            if i >= fadeStart && i < lyrSw {
                c[o + 10] = min(c[o + 10], 1 - cosRamp(i, fadeStart, lyrSw))
                if syncRhythm {
                    c[o + 0] = min(c[o + 0], 1 - cosRamp(i, max(1, fadeStart - 1), lyrSw))
                    c[o + 6] = max(c[o + 6], 0.56 * cosRamp(i, fadeStart, lyrSw))
                    c[o + 4] = max(c[o + 4], 0.28 * cosRamp(i, fadeStart, lyrSw))
                    c[o + 5] = max(c[o + 5], 0.36 * cosRamp(i, fadeStart, lyrSw))
                }
            } else if i >= lyrSw {
                c[o + 10] = 0
                c[o + 11] = max(c[o + 11], cosRamp(i, lyrSw, min(steps - 2, lyrSw + 4)))
                if syncRhythm {
                    c[o + 0] = i > lyrSw + 1 ? 0 : min(c[o + 0], 1 - cosRamp(i, fadeStart, lyrSw + 1))
                    let washOut = 1 - cosRamp(i, lyrSw, instTail)
                    c[o + 1] = min(c[o + 1], washOut)
                    c[o + 2] = min(c[o + 2], washOut)
                    c[o + 6] = max(c[o + 6], 0.62 * washOut)
                    let bringB = cosRamp(i, lyrSw, beatDone)
                    c[o + 3] = max(c[o + 3], bringB)
                    c[o + 4] = max(c[o + 4], 0.28 + 0.72 * bringB)
                    c[o + 5] = max(c[o + 5], 0.36 + 0.64 * bringB)
                    c[o + 8] = min(c[o + 8], 1 - bringB)
                } else if c[o + 0] > 0.20 {
                    c[o + 1] *= 0.68
                    c[o + 2] *= 0.76
                    c[o + 3] = min(c[o + 3], 0.12)
                    c[o + 4] = min(c[o + 4], 0.20)
                    c[o + 5] = min(c[o + 5], 0.24)
                }
            }

            if i <= echoEnd {
                let shortEcho = 0.40 * sinf(.pi * cosRamp(i, echoStart, echoEnd))
                c[o + 13] = max(min(c[o + 13], 0.42), shortEcho)
                if syncRhythm { c[o + 12] = max(min(c[o + 12], 0.42), shortEcho * 0.85) }
            } else if i > lyrSw + 5 {
                c[o + 13] = 0
                if syncRhythm { c[o + 12] = 0 }
            }
        }
        return lyrSw
    }

    private static func isDownbeat(_ seq: [Float], step: Int) -> Bool {
        let o = step * inDim
        return seq[o + 150] > 0.5 && seq[o + 146] > 0.5
    }

    private static func meanSeqCol(_ seq: [Float], col: Int, from: Int, to: Int) -> Float {
        var sum = 0.0
        var count = 0
        for i in max(0, from)..<min(steps, to) {
            let o = i * inDim
            if seq[o + 150] > 0.5 {
                sum += Double(seq[o + col])
                count += 1
            }
        }
        return count > 0 ? Float(sum / Double(count)) : 0
    }

    private static func findFirstVocalStepSeconds(_ p: LiquidMixTrackProfile) -> Double {
        let limit = min(p.validBeats, steps)
        for k in 0..<limit {
            if p.seqIn[k * inDim + 150] <= 0.5 || p.inStepTimes[k].isNaN { continue }
            let cur = p.seqIn[k * inDim + 128]
            let next = (k + 1 < limit && p.seqIn[(k + 1) * inDim + 150] > 0.5) ? p.seqIn[(k + 1) * inDim + 128] : 0
            if (cur > 0.28 && next > 0.24) || (k > 0 && cur > 0.52) {
                return p.inStepTimes[k]
            }
        }
        return -1.0
    }

    private static func findClosestStepTime(
        _ times: [Double],
        seq: [Float],
        target: Double,
        minTime: Double,
        maxTime: Double,
        downbeatOnly: Bool
    ) -> Double? {
        var best: Double?
        var bestDist = Double.greatestFiniteMagnitude
        for k in 0..<steps {
            let t = times[k]
            if t.isNaN || t < minTime || t > maxTime { continue }
            if downbeatOnly && !isDownbeat(seq, step: k) { continue }
            let d = abs(t - target)
            if d < bestDist {
                bestDist = d
                best = t
            }
        }
        return best
    }

    private static func pickPeaks(_ p: [Float], threshold: Float, minDist: Int) -> [Int] {
        guard p.count >= 3 else { return [] }
        var peaks: [Int] = []
        for i in 1..<(p.count - 1) {
            if p[i] >= threshold && p[i] >= p[i - 1] && p[i] >= p[i + 1] {
                if peaks.isEmpty || i - peaks[peaks.count - 1] >= minDist {
                    peaks.append(i)
                } else if p[i] > p[peaks[peaks.count - 1]] {
                    peaks[peaks.count - 1] = i
                }
            }
        }
        return peaks
    }

    private static func cosRamp(_ step: Int, _ startStep: Int, _ endStep: Int) -> Float {
        if step <= startStep { return 0 }
        if step >= endStep { return 1 }
        let u = Float(step - startStep) / Float(max(1, endStep - startStep))
        return 0.5 - 0.5 * cosf(.pi * u)
    }

    private static func sigmoid(_ x: Float) -> Float {
        1.0 / (1.0 + expf(-min(max(x, -30), 30)))
    }

    private static func softmaxWithTemperature(_ x: [Float], temperature: Float) -> [Float] {
        guard !x.isEmpty else { return [] }
        let t = max(0.2, temperature)
        let mx = x.max() ?? 0
        let e = x.map { expf(($0 - mx) / t) }
        let s = max(1e-8, e.reduce(0, +))
        return e.map { $0 / s }
    }
}
