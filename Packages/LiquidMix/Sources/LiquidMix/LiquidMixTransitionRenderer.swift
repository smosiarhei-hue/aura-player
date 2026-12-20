import AVFoundation
import Foundation

public struct LiquidMixRenderedPCM: Sendable {
    public let sampleRate: Int
    public let interleaved: [Float]
    public let incomingEndPositionSec: Double
    public let peakLevel: Float
    public let softClipCount: Int
    public let usedNeuralMixer: Bool
    public let usedKimVocalStems: Bool
}

public enum LiquidMixTransitionRenderer {
    public static let renderSampleRate = 44_100

    /// Full production pipeline: decodes tracks with AVAssetReader, optionally runs Kim_Vocal_2 MDX-Net,
    /// renders the PreHold + 16-channel Blend transition to Float32 CAF, and prepares dry Deck B for LAND.
    public static func render(
        outgoingURL: URL,
        incomingURL: URL,
        plan: LiquidMixTransitionPlan,
        outputDirectory: URL? = nil,
        explicitKimVocalURL: URL? = nil,
        predecodedOutgoing: LiquidMixAudioWindow? = nil,
        predecodedIncoming: LiquidMixAudioWindow? = nil,
        enableStemSeparation: Bool = true
    ) async throws -> LiquidMixRenderResult {
        let dir = outputDirectory ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let preSrcAdv = LiquidMixAnalyzer.computePreHoldSourceAdvance(plan.preHoldSeconds, outTempoRatio: plan.outgoingLoopTempoRatio)
        let outRate = Double(max(0.82, min(1.18, plan.outgoingLoopTempoRatio)))
        let inRate = Double(max(0.82, min(1.18, plan.incomingTempoRatio)))
        let outNeededSec = max(4.0, preSrcAdv + plan.blendDurationSeconds * outRate + 0.6)
        let inNeededSec = max(4.0, plan.blendDurationSeconds * inRate + 0.6)

        let slicedOut = (predecodedOutgoing?.sampleRate == renderSampleRate && predecodedOutgoing?.channels == 2)
            ? predecodedOutgoing?.sliced(startSeconds: max(0.0, plan.mixTriggerOutSec), maxDurationSeconds: outNeededSec)
            : nil
        let slicedIn = (predecodedIncoming?.sampleRate == renderSampleRate && predecodedIncoming?.channels == 2)
            ? predecodedIncoming?.sliced(startSeconds: max(0.0, plan.incomingEntrySec), maxDurationSeconds: inNeededSec)
            : nil

        async let outWinTask: LiquidMixAudioWindow = {
            if let slicedOut { return slicedOut }
            return try await LiquidMixAudioDecoder.decodeWindow(
                from: outgoingURL,
                startSeconds: max(0.0, plan.mixTriggerOutSec),
                maxDurationSeconds: outNeededSec,
                targetSampleRate: renderSampleRate,
                targetChannels: 2
            )
        }()
        async let inWinTask: LiquidMixAudioWindow = {
            if let slicedIn { return slicedIn }
            return try await LiquidMixAudioDecoder.decodeWindow(
                from: incomingURL,
                startSeconds: max(0.0, plan.incomingEntrySec),
                maxDurationSeconds: inNeededSec,
                targetSampleRate: renderSampleRate,
                targetChannels: 2
            )
        }()

        let outWin = try await outWinTask
        let inWin = try await inWinTask

        let outStems: LiquidMixNeuralStems?
        let inStems: LiquidMixNeuralStems?
        if enableStemSeparation {
            outStems = await MdxNetStemSeparator.shared.separateVocalAndInstrumentalStems(
                interleaved: outWin.interleaved,
                channels: 2,
                sourceSampleRate: outWin.sampleRate,
                targetSampleRate: renderSampleRate,
                explicitModelURL: explicitKimVocalURL
            )
            inStems = await MdxNetStemSeparator.shared.separateVocalAndInstrumentalStems(
                interleaved: inWin.interleaved,
                channels: 2,
                sourceSampleRate: inWin.sampleRate,
                targetSampleRate: renderSampleRate,
                explicitModelURL: explicitKimVocalURL
            )
        } else {
            outStems = nil
            inStems = nil
        }

        let pcm = renderWindow(
            outgoing: outWin,
            incoming: inWin,
            plan: plan,
            outStems: outStems,
            inStems: inStems
        )

        let renderURL = dir.appendingPathComponent("lmx-mix-\(UUID().uuidString).caf")
        try LiquidMixAudioDecoder.writeStereoInterleavedCAF(pcm.interleaved, sampleRate: pcm.sampleRate, to: renderURL)

        let (_, dryScratch) = try await LiquidMixAudioDecoder.openPlaybackSource(incomingURL)
        let dryURL = dryScratch ?? incomingURL

        return LiquidMixRenderResult(
            renderedFileURL: renderURL,
            dryIncomingURL: dryURL,
            transitionStartOutSec: outWin.windowStartSec,
            transitionDurationSec: Double(pcm.interleaved.count / 2) / Double(pcm.sampleRate),
            incomingStartSec: inWin.windowStartSec,
            incomingEndPositionSec: pcm.incomingEndPositionSec,
            handoverFraction: plan.handoverFraction,
            usedNeuralMixer: pcm.usedNeuralMixer,
            usedKimVocalStems: pcm.usedKimVocalStems,
            style: plan.style,
            phraseBars: plan.phraseBars,
            vocalCueReason: plan.vocalCueReason
        )
    }

    /// Pure deterministic PCM renderer usable directly in both production rendering and XCTest/SwiftTesting suites.
    public static func renderWindow(
        outgoing: LiquidMixAudioWindow,
        incoming: LiquidMixAudioWindow,
        plan: LiquidMixTransitionPlan,
        outStems: LiquidMixNeuralStems? = nil,
        inStems: LiquidMixNeuralStems? = nil
    ) -> LiquidMixRenderedPCM {
        let sr = outgoing.sampleRate
        let preHoldFrames = max(0, Int(round(plan.preHoldSeconds * Double(sr))))
        let blendFrames = max(sr / 2, Int(round(plan.blendDurationSeconds * Double(sr))))
        let totalFrames = preHoldFrames + blendFrames

        let outStretch = WsolaTimeStretch(
            sampleRate: sr,
            fullInterleaved: outgoing.interleaved,
            vocInterleaved: outStems?.vocalStereo,
            instInterleaved: outStems?.instrumentalStereo,
            startFrame: 0,
            initialRate: 1.0
        )
        let inStretch = WsolaTimeStretch(
            sampleRate: sr,
            fullInterleaved: incoming.interleaved,
            vocInterleaved: inStems?.vocalStereo,
            instInterleaved: inStems?.instrumentalStereo,
            startFrame: 0,
            initialRate: plan.isBeatMatched ? plan.incomingTempoRatio : 1.0
        )

        if plan.isBeatMatched && !plan.useBeatLoop && abs(plan.outgoingLoopTempoRatio - 1.0) > 0.002 {
            let rampSec = plan.preHoldSeconds >= 0.8
                ? max(0.8, plan.preHoldSeconds * 0.92)
                : max(0.30, min(0.65, plan.blendDurationSeconds * 0.10))
            outStretch.rampRate(to: plan.outgoingLoopTempoRatio, durationSeconds: rampSec)
        }

        let effectiveBeatSec: Double
        if plan.matchedBpm > 30 {
            effectiveBeatSec = 60.0 / plan.matchedBpm
        } else if plan.outgoingBpm > 30 {
            effectiveBeatSec = min(max(60.0 / plan.outgoingBpm, 0.30), 0.90)
        } else {
            effectiveBeatSec = min(max(plan.blendDurationSeconds / Double(max(8, plan.phraseBars * 4)), 0.32), 0.85)
        }
        let beatHz = 1.0 / max(0.25, effectiveBeatSec)

        let outCrossover = DeckBassCrossover(sampleRate: sr, channels: 2)
        let inCrossover = DeckBassCrossover(sampleRate: sr, channels: 2)
        let outEcho = BeatEchoTail(sampleRate: sr, beatPeriodSec: effectiveBeatSec)
        let outVocEcho = BeatEchoTail(sampleRate: sr, beatPeriodSec: effectiveBeatSec)

        let neuralCurves: [Float]? = {
            if let curves = plan.neuralMixerCurves,
               curves.count >= LiquidMixTrackProfile.steps * LiquidMixTrackProfile.channels {
                return curves
            }
            return nil
        }()
        let washReverb = (neuralCurves != nil || plan.style == .quickDropCut) ? StereoDjWashReverb(sampleRate: sr) : nil
        let needsRiser = plan.style == .quickDropCut || plan.style == .tapeStopDrop || plan.style == .rhythmicBeatGate
        let riser = needsRiser ? DjTransitionRiser(sampleRate: sr) : nil
        let dropT: Double = {
            if let neuralCurves {
                for i in 4...(LiquidMixTrackProfile.steps - 6) {
                    if neuralCurves[i * LiquidMixTrackProfile.channels + 3] >= 0.50 {
                        return min(max(Double(i) / Double(LiquidMixTrackProfile.steps - 1), 0.18), 0.82)
                    }
                }
                return 0.50
            }
            switch plan.style {
            case .tapeStopDrop: return 0.45
            case .quickDropCut: return 0.49
            case .mashupReverseOverBeat: return 0.54
            default: return 0.50
            }
        }()

        let limiter = StereoPeakHoldLimiter(sampleRate: sr)
        var rendered = [Float](repeating: 0, count: totalFrames * 2)

        // Loop capture & BeatRoll buffers
        let loopCapacityFrames = (plan.useBeatLoop && plan.loopBeatsSeconds >= 0.5)
            ? max(sr / 2, Int(plan.loopBeatsSeconds * Double(sr)))
            : 0
        var loopCapture: [Float] = loopCapacityFrames > 0 ? [Float](repeating: 0, count: loopCapacityFrames * 2) : []
        var loopWrite = 0
        var loopFilled = 0
        var loopPlayer: BeatLoopPlayer?

        let rollBeatFrames = plan.style == .quickDropCut ? min(max(Int(Double(sr) * min(max(effectiveBeatSec, 0.25), 1.0)), 2048), sr) : 0
        var rollInstBuf = rollBeatFrames > 0 ? [Float](repeating: 0, count: rollBeatFrames * 2) : []
        var rollVocBuf = rollBeatFrames > 0 ? [Float](repeating: 0, count: rollBeatFrames * 2) : []
        var rollCaptured = 0
        var rollPlayPos = 0
        var rollArmed = plan.style == .quickDropCut
        var tapeBrakeTriggered = false
    var nativeBpmReturnTriggered = false
    var inKickGlueEnv: Float = 0
    let kickAttackCoeff: Float = expf(-1.0 / (0.018 * Float(sr)))
    let kickReleaseCoeff: Float = expf(-1.0 / (0.22 * Float(sr)))
        var phase3RateReleased = false

        var gatePhase = 0.0
        var neuralEchoWetHold: Float = 0
        var neuralVocEchoWetHold: Float = 0
        var neuralReverbHold: Float = 0
        var envVocOut: Float = 0
        var envVocIn: Float = 0
        let vocEnvCoeff: Float = 1.0 - expf(-1.0 / (0.025 * Float(sr)))
        let echoReleaseCoeff: Float = expf(-1.0 / (0.55 * Float(sr)))
        let vocEchoReleaseCoeff: Float = expf(-1.0 / (0.65 * Float(sr)))
        let revReleaseCoeff: Float = expf(-1.0 / (0.75 * Float(sr)))
        let phase3ReleaseCoeff: Float = expf(-1.0 / (0.06 * Float(sr)))

        let outHasStems = outStems != nil
        let inHasStems = inStems != nil
        let inGain = min(max(plan.incomingGain.isFinite ? plan.incomingGain : 1.0, 0.55), 1.60)

        for f in 0..<totalFrames {
            // 1. PreHold Phase
            if f < preHoldFrames {
                let sample = outStretch.nextFrame()
                let base = f * 2
                let rawL = sample.eof ? 0 : sample.fullL
                let rawR = sample.eof ? 0 : sample.fullR
                if loopCapacityFrames > 0 {
                    let lc = loopWrite * 2
                    loopCapture[lc] = rawL
                    loopCapture[lc + 1] = rawR
                    loopWrite = (loopWrite + 1) % loopCapacityFrames
                    if loopFilled < loopCapacityFrames { loopFilled += 1 }
                }
                let limited = limiter.process(rawL: rawL, rawR: rawR)
                rendered[base] = limited.l
                rendered[base + 1] = limited.r
                continue
            }

            if f == preHoldFrames && loopCapacityFrames > 0 && loopFilled > 256 && loopPlayer == nil {
                var ordered = [Float](repeating: 0, count: loopFilled * 2)
                if loopFilled < loopCapacityFrames {
                    ordered.replaceSubrange(0..<(loopFilled * 2), with: loopCapture[0..<(loopFilled * 2)])
                } else {
                    let firstPart = loopCapacityFrames - loopWrite
                    ordered.replaceSubrange(0..<(firstPart * 2), with: loopCapture[(loopWrite * 2)..<(loopCapacityFrames * 2)])
                    if loopWrite > 0 {
                        ordered.replaceSubrange((firstPart * 2)..<(loopFilled * 2), with: loopCapture[0..<(loopWrite * 2)])
                    }
                }
                let lp = BeatLoopPlayer(capturedInterleaved: ordered, sampleRate: sr)
                lp.setRate(Double(plan.outgoingLoopTempoRatio))
                loopPlayer = lp
            }

            // 2. Blend Phase
            let mixIdx = f - preHoldFrames
            let t = min(max(Double(mixIdx) / Double(max(1, blendFrames - 1)), 0.0), 1.0)

            var outInstL: Float = 0, outInstR: Float = 0
            var outVocL: Float = 0, outVocR: Float = 0
            if let loopPlayer {
                let lf = loopPlayer.readFrame()
                outInstL = lf.l
                outInstR = lf.r
            } else {
                let sOut = outStretch.nextFrame()
                if !sOut.eof {
                    if outHasStems {
                        outInstL = sOut.instL; outInstR = sOut.instR
                        outVocL = sOut.vocL; outVocR = sOut.vocR
                    } else {
                        outInstL = sOut.fullL; outInstR = sOut.fullR
                    }
                }
            }

            if rollArmed && rollBeatFrames > 0 && loopPlayer == nil {
                let rollEnd = min(max(dropT, 0.25), 0.78)
                let rollStart = max(0.14, rollEnd - 0.25)
                let beatFrac = min(max(effectiveBeatSec / max(0.5, plan.blendDurationSeconds), 0.08), rollStart)
                let capStart = max(0.0, rollStart - beatFrac * 1.15)
                if t >= capStart && t < rollStart && rollCaptured < rollBeatFrames {
                    let off = rollCaptured * 2
                    rollInstBuf[off] = outInstL; rollInstBuf[off + 1] = outInstR
                    rollVocBuf[off] = outVocL; rollVocBuf[off + 1] = outVocR
                    rollCaptured += 1
                } else if t >= rollStart && t < rollEnd && rollCaptured >= max(512, rollBeatFrames / 2) {
                    let rollSpan = max(0.05, rollEnd - rollStart)
                    let rollU = (t - rollStart) / rollSpan
                    let sliceDiv = rollU < 0.44 ? 2 : (rollU < 0.76 ? 4 : 8)
                    let sliceFrames = min(max(rollBeatFrames / sliceDiv, 512), rollCaptured)
                    if rollPlayPos >= sliceFrames { rollPlayPos = 0 }
                    let rOff = rollPlayPos * 2
                    let seamFade: Float = rollPlayPos < 32
                        ? Float(rollPlayPos) / 32.0
                        : (rollPlayPos > sliceFrames - 32 ? Float(sliceFrames - rollPlayPos) / 32.0 : 1.0)
                    outInstL = outInstL * (1 - seamFade) + rollInstBuf[rOff] * seamFade
                    outInstR = outInstR * (1 - seamFade) + rollInstBuf[rOff + 1] * seamFade
                    outVocL = outVocL * (1 - seamFade) + rollVocBuf[rOff] * seamFade
                    outVocR = outVocR * (1 - seamFade) + rollVocBuf[rOff + 1] * seamFade
                    rollPlayPos += 1
                } else if t >= rollEnd {
                    rollArmed = false
                }
            }

            // Smooth end-of-AutoMix return to Track B's native 1.0x BPM (prevents abrupt speed snap after handover)
            if !nativeBpmReturnTriggered && plan.isBeatMatched && t >= 0.78 && abs(plan.incomingTempoRatio - 1.0) >= 0.008 {
                nativeBpmReturnTriggered = true
                let returnSec = min(max((0.985 - t) * plan.blendDurationSeconds, 0.80), 4.5)
                inStretch.rampRate(to: 1.0, durationSeconds: returnSec)
            }

            // Adaptive tempo-matched turntable vinyl-brake landing STRICTLY on dropT (never overshooting or warping off-drop crossfades!)
            let isShortBeatMatchedDrop = !rollArmed &&
                plan.isBeatMatched &&
                dropT >= 0.30 && dropT <= 0.68 &&
                (plan.phraseBars <= 4 || plan.blendDurationSeconds <= 11.5) &&
                (plan.style == .vocalSafeCut || plan.style == .filterEchoSweep)
            let maxTapeBrakeSec = max(1.0, plan.blendDurationSeconds * 0.36)
            let maxShortBrakeSec = max(0.80, plan.blendDurationSeconds * 0.26)
            let brakeDur = plan.style == .tapeStopDrop
                ? min(max(4.0 * effectiveBeatSec, 1.45), min(2.90, maxTapeBrakeSec))
                : min(max(2.5 * effectiveBeatSec, 0.95), min(1.85, maxShortBrakeSec))
            let brakeSpanT = brakeDur / max(2.0, plan.blendDurationSeconds)
            let tapeBrakeStart = min(max(0.12, dropT - brakeSpanT), max(0.12, dropT - 0.04))
            if (plan.style == .tapeStopDrop || isShortBeatMatchedDrop) && !tapeBrakeTriggered && t >= tapeBrakeStart && loopPlayer == nil {
                tapeBrakeTriggered = true
                let minBrakeRate: Float = plan.style == .tapeStopDrop ? 0.08 : 0.20
                outStretch.rampVinylBrake(to: minBrakeRate, durationSeconds: brakeDur)
            }

            let sIn = inStretch.nextFrame()
            // Ramp boosted/attenuated inGain smoothly back to unity (1.0) over t=0.72..0.96 so dry Track B resumes seamlessly.
            let tailU = min(max((t - 0.72) / 0.24, 0.0), 1.0)
            let tailRamp = Float(0.5 - 0.5 * cos(.pi * tailU))
            let frameInGain = inGain + (1.0 - inGain) * tailRamp
            var inInstL: Float = 0, inInstR: Float = 0
            var inVocL: Float = 0, inVocR: Float = 0
            if !sIn.eof {
                if inHasStems {
                    inInstL = sIn.instL * frameInGain; inInstR = sIn.instR * frameInGain
                    inVocL = sIn.vocL * frameInGain; inVocR = sIn.vocR * frameInGain
                } else {
                    inInstL = sIn.fullL * frameInGain; inInstR = sIn.fullR * frameInGain
                }
            }

            if neuralCurves != nil {
                let gateMult = (plan.style == .rhythmicBeatGate && t >= 0.28) ? 4.0 : 2.0
                gatePhase += 2.0 * .pi * beatHz * gateMult / Double(sr)
                if gatePhase > .pi * 2.0 { gatePhase -= .pi * 2.0 }
            } else if plan.style == .rhythmicBeatGate {
                let subDiv = t < 0.45 ? 2.0 : (t < 0.80 ? 4.0 : 2.0)
                gatePhase += 2.0 * .pi * beatHz * subDiv / Double(sr)
                if gatePhase > .pi * 2.0 { gatePhase -= .pi * 2.0 }
            }

            var p = MixerFrameParams()
            if let neuralCurves {
                p = computeNeuralParameters(curves: neuralCurves, t: t)
                if plan.style == .quickDropCut {
                    if t >= dropT {
                        let dropU = min(max((t - dropT) / max(0.15, 1.0 - dropT), 0.0), 1.0)
                        p.hpfInHz = 20
                        p.lowIn = max(p.lowIn, min(1.18, Float(0.95 + 0.23 * max(0.0, 1.0 - dropU * 2.2))))
                        p.highIn = max(p.highIn, 0.85)
                        p.lowOut = max(p.lowOut, Float(0.42 * pow(1.0 - dropU, 1.5)))
                        p.hpfOutHz = min(p.hpfOutHz, 120 + Float(180.0 * dropU))
                        p.reverbWash = max(p.reverbWash, Float(0.42 * cos(dropU * .pi * 0.48)))
                    } else {
                        let preU = t / max(0.08, dropT)
                        p.reverbWash = max(p.reverbWash, Float(0.32 * preU))
                    }
                }
                if p.gateDepth > 0.01 {
                    let lfo = Float(0.5 + 0.5 * cos(gatePhase))
                    let shaped = plan.style == .rhythmicBeatGate ? powf(lfo, 2.2) : lfo
                    let gateEnv = 1.0 - p.gateDepth * (1.0 - shaped)
                    p.lowOut *= gateEnv
                    p.highOut *= gateEnv
                }

                let inPhase3Clean = p.vocInGain >= 0.85 && p.vocOutGain <= 0.03 &&
                    p.lowOut <= 0.03 && p.highOut <= 0.03 &&
                    p.echoSendOut <= 0.03 && p.vocEchoSendOut <= 0.03 && p.reverbWash <= 0.03
                if inPhase3Clean {
                    neuralEchoWetHold *= phase3ReleaseCoeff
                    neuralVocEchoWetHold *= phase3ReleaseCoeff
                    neuralReverbHold *= phase3ReleaseCoeff
                    if neuralEchoWetHold < 0.004 { neuralEchoWetHold = 0 }
                    if neuralVocEchoWetHold < 0.004 { neuralVocEchoWetHold = 0 }
                    if neuralReverbHold < 0.004 { neuralReverbHold = 0 }
                } else {
                    neuralEchoWetHold = max(neuralEchoWetHold * echoReleaseCoeff, p.echoSendOut * 0.72)
                    neuralVocEchoWetHold = max(neuralVocEchoWetHold * vocEchoReleaseCoeff, p.vocEchoSendOut * 0.78)
                    neuralReverbHold = max(neuralReverbHold * revReleaseCoeff, p.reverbWash)
                }
                if t > 0.94 {
                    let rf = min(max(Float((1.0 - t) / 0.06), 0), 1)
                    neuralReverbHold *= rf
                }
                if t > 0.95 {
                    let tf = min(max(Float((1.0 - t) / 0.05), 0), 1)
                    neuralEchoWetHold *= tf
                    neuralVocEchoWetHold *= tf
                }
                p.echoWetOut = max(p.echoWetOut, neuralEchoWetHold)
                p.vocEchoWetOut = max(p.vocEchoWetOut, neuralVocEchoWetHold)
                p.reverbWash = max(p.reverbWash, neuralReverbHold)

                if inPhase3Clean && !phase3RateReleased &&
                    p.echoWetOut <= 0.02 && p.vocEchoWetOut <= 0.02 && p.reverbWash <= 0.02 {
                    phase3RateReleased = true
                    inStretch.rampRate(to: 1.0, durationSeconds: min(2.5, max(0.3, (1.0 - t) * plan.blendDurationSeconds)))
                }
            } else {
                p = computeStyleParameters(style: plan.style, isBeatMatched: plan.isBeatMatched, t: t, gatePhaseRad: gatePhase)
            }

            // Anti-clash dry vocal duck
            if outHasStems && inHasStems {
                let ampA = max(abs(outVocL), abs(outVocR))
                let ampB = max(abs(inVocL), abs(inVocR))
                envVocOut += vocEnvCoeff * (ampA - envVocOut)
                envVocIn += vocEnvCoeff * (ampB - envVocIn)
                if p.vocOutGain > 0.05 && p.vocInGain > 0.05 && envVocOut > 0.02 && envVocIn > 0.02 {
                    let duck = min(max(1.0 - min(envVocOut, envVocIn) * 14.0, 0), 1)
                    if t < 0.52 { p.vocInGain *= duck } else { p.vocOutGain *= duck }
                }
            }

            // Sub-bass power ceiling & headroom bus scaling
            let lowSum = p.lowOut + p.lowIn
            if lowSum > 1.08 {
                let ls = 1.08 / lowSum
                p.lowOut *= ls; p.lowIn *= ls
            }
            let lowPow = p.lowOut * p.lowOut + p.lowIn * p.lowIn
            if lowPow > 1.0 {
                let lp = sqrtf(1.0 / lowPow)
                p.lowOut *= lp; p.lowIn *= lp
            }

            let dryA = min(max(max(p.lowOut, max(p.highOut, outHasStems ? p.vocOutGain : 0)), 0), 1)
            let dryB = min(max(max(p.lowIn, max(p.highIn, inHasStems ? p.vocInGain : 0)), 0), 1)
            let wetLoad = 0.58 * p.echoWetOut + 0.58 * p.vocEchoWetOut + 0.44 * p.reverbWash
            let outInstMax = max(p.lowOut, p.highOut)
            let outSplitAct: Float = (outHasStems && p.vocOutGain > 0.05 && outInstMax > 0.05)
                ? max(abs(p.highOut - p.lowOut) / max(1e-4, outInstMax), max(min(max((p.hpfOutHz - 22) / 35, 0), 1), min(max((19200 - p.lpfOutHz) / 3000, 0), 1)))
                : 0
            let inInstMax = max(p.lowIn, p.highIn)
            let inSplitAct: Float = (inHasStems && p.vocInGain > 0.05 && inInstMax > 0.05)
                ? max(abs(p.highIn - p.lowIn) / max(1e-4, inInstMax), max(min(max((p.hpfInHz - 22) / 35, 0), 1), min(max((19200 - p.lpfInHz) / 3000, 0), 1)))
                : 0
            let decorrTrim = 1.0 - 0.065 * max(outSplitAct * min(outInstMax, p.vocOutGain), inSplitAct * min(inInstMax, p.vocInGain))
            let busScale: Float
            if (dryB < 0.002 || dryA < 0.002) && wetLoad < 0.003 && decorrTrim > 0.999 {
                busScale = 1.0
            } else {
                let pMid = dryA * dryA + dryB * dryB + wetLoad * wetLoad
                let cohPeak = 0.92 * (dryA + dryB) + 0.90 * wetLoad
                busScale = min(max(decorrTrim * min(0.94 / sqrtf(max(0.8836, pMid)), 0.94 / max(0.94, cohPeak)), 0.50), 1.0)
            }

            outCrossover.processFrame(
                &outInstL, &outInstR,
                lowGain: p.lowOut * busScale,
                highGain: p.highOut * busScale,
                djHighPassHz: p.hpfOutHz,
                midDuckGain: p.midOutGain,
                djLowPassHz: p.lpfOutHz,
                bypassWhenUnity: false
            )
            if p.echoSendOut > 0.01 || p.echoWetOut > 0.01 {
                outEcho.processFrame(&outInstL, &outInstR, sendAmount: p.echoSendOut, wetLevel: p.echoWetOut)
            }

            let inEnergy = max(abs(inInstL), abs(inInstR))
            let kCoeff = inEnergy > inKickGlueEnv ? kickAttackCoeff : kickReleaseCoeff
            inKickGlueEnv = kCoeff * inKickGlueEnv + (1.0 - kCoeff) * inEnergy

            if outHasStems {
                let isVocOverBeat = plan.style == .mashupVocalOverBeat || plan.style == .mashupStemBridge
                let beatRideActive = isVocOverBeat && p.lowIn > 0.22 && p.vocOutGain > 0.18
                // Very gentle rhythmic glue (max -5%) so overlapping vocals stay steady without tremor
                let vocBeatDuck: Float = beatRideActive
                    ? min(max(1.0 - 0.05 * min(max(inKickGlueEnv * 1.8, 0.0), 1.0), 0.95), 1.0)
                    : 1.0
                outVocL *= busScale * vocBeatDuck
                outVocR *= busScale * vocBeatDuck
                // Keep AI-separated vocal centered & artifact-free: tighten noisy side-channel hiss instead of boosting it
                if beatRideActive {
                    let midV = 0.5 * (outVocL + outVocR)
                    let sideV = 0.5 * (outVocL - outVocR) * 0.78
                    outVocL = midV + sideV
                    outVocR = midV - sideV
                }
                let effVocSend: Float = beatRideActive ? max(p.vocEchoSendOut, 0.34) : p.vocEchoSendOut
                let vocInActive: Float = min(max((envVocIn - 0.018) / 0.14, 0.0), 1.0)
                let effVocWet: Float = (beatRideActive ? max(p.vocEchoWetOut, 0.28) : p.vocEchoWetOut) * (beatRideActive ? (1.0 - 0.85 * vocInActive) : 1.0)
                if beatRideActive && p.reverbWash < 0.22 {
                    p.reverbWash = 0.22 * (1.0 - 0.85 * vocInActive)
                }
                if effVocSend > 0.01 || effVocWet > 0.01 {
                    outVocEcho.processFrame(&outVocL, &outVocR, sendAmount: effVocSend, wetLevel: effVocWet, dryGain: p.vocOutGain)
                } else {
                    outVocL *= p.vocOutGain; outVocR *= p.vocOutGain
                }
            }

            if let washReverb, p.reverbWash > 0.01 {
                washReverb.processFrame(instL: &outInstL, instR: &outInstR, vocL: outVocL, vocR: outVocR, wet: p.reverbWash)
            }

            inCrossover.processFrame(
                &inInstL, &inInstR,
                lowGain: p.lowIn * busScale,
                highGain: p.highIn * busScale,
                djHighPassHz: p.hpfInHz,
                midDuckGain: p.midDuckIn,
                djLowPassHz: p.lpfInHz,
                bypassWhenUnity: false
            )
            if inHasStems {
                let vgIn = p.vocInGain * busScale
                inVocL *= vgIn; inVocR *= vgIn
            }

            let riserSample: (l: Float, r: Float) = riser?.processFrame(
                t: t,
                dropT: dropT,
                enableSubDrop: plan.style == .quickDropCut
            ) ?? (l: 0, r: 0)
            let mixL = outInstL + outVocL + inInstL + inVocL + riserSample.l
            let mixR = outInstR + outVocR + inInstR + inVocR + riserSample.r
            let out = limiter.process(rawL: mixL, rawR: mixR)
            let dstBase = f * 2
            rendered[dstBase] = out.l
            rendered[dstBase + 1] = out.r
        }

        let inEndPos = incoming.windowStartSec + (inStretch.currentSourceFrame() / Double(sr))
        return LiquidMixRenderedPCM(
            sampleRate: sr,
            interleaved: rendered,
            incomingEndPositionSec: inEndPos,
            peakLevel: limiter.peakLevel,
            softClipCount: limiter.softClipCount,
            usedNeuralMixer: neuralCurves != nil,
            usedKimVocalStems: outHasStems && inHasStems
        )
    }

    // MARK: - 16-Channel Mixer Parameters

    private struct MixerFrameParams {
        var lowOut: Float = 1
        var highOut: Float = 1
        var lowIn: Float = 0
        var highIn: Float = 0
        var hpfOutHz: Float = 20
        var hpfInHz: Float = 20
        var lpfOutHz: Float = 20000
        var lpfInHz: Float = 20000
        var midDuckIn: Float = 1
        var midOutGain: Float = 1
        var echoSendOut: Float = 0
        var echoWetOut: Float = 0
        var vocOutGain: Float = 1
        var vocInGain: Float = 0
        var vocEchoSendOut: Float = 0
        var vocEchoWetOut: Float = 0
        var gateDepth: Float = 0
        var reverbWash: Float = 0
    }

    private static func computeNeuralParameters(curves c: [Float], t: Double) -> MixerFrameParams {
        let n = LiquidMixTrackProfile.steps
        let ch = LiquidMixTrackProfile.channels
        let safeT = t.isFinite ? t : 0.0
        let pos = min(max(safeT, 0.0), 1.0) * Double(n - 1)
        let i0 = Int(floor(pos))
        let i1 = min(n - 1, i0 + 1)
        let fr = Float(pos - Double(i0))
        func val(_ k: Int) -> Float { c[i0 * ch + k] * (1 - fr) + c[i1 * ch + k] * fr }

        var lo = val(0), mo = val(1), ho = val(2), li = val(3), mi = val(4), hi = val(5)
        if lo + li > 1.08 {
            let bs = 1.08 / (lo + li)
            lo *= bs; li *= bs
        }
        let pw = lo * lo + li * li
        if pw > 1.0 {
            let s = sqrtf(1.0 / pw)
            lo *= s; li *= s
        }

        var p = MixerFrameParams()
        p.lowOut = min(max(lo, 0), 1)
        p.lowIn = min(max(li, 0), 1)
        p.highOut = min(max(0.72 * mo + 0.28 * max(mo, ho), 0), 1)
        p.midOutGain = min(max(mo / max(p.highOut, 0.05), 0.35), 1.0)
        p.highIn = min(max(0.72 * mi + 0.28 * max(mi, hi), 0), 1)
        p.midDuckIn = min(max(mi / max(p.highIn, 0.05), 0.35), 1.0)

        func hpfHz(_ x: Float) -> Float { x < 0.02 ? 20 : Float(20.0 * pow(150.0, Double(min(max(x, 0), 1)))) }
        func lpfHz(_ x: Float) -> Float { x > 0.985 ? 20000 : Float(20000.0 * pow(300.0 / 20000.0, 1.0 - Double(min(max(x, 0), 1)))) }
        p.hpfOutHz = hpfHz(val(6))
        p.lpfOutHz = lpfHz(val(7))
        p.hpfInHz = hpfHz(val(8))
        p.lpfInHz = lpfHz(val(9))
        p.vocOutGain = min(max(val(10), 0), 1)
        p.vocInGain = min(max(val(11), 0), 1)
        p.echoSendOut = min(max(val(12), 0), 1)
        p.echoWetOut = p.echoSendOut * 0.9
        p.vocEchoSendOut = min(max(val(13), 0), 1)
        p.vocEchoWetOut = p.vocEchoSendOut * 0.8
        p.gateDepth = min(max(val(14), 0), 1)
        p.reverbWash = min(max(val(15), 0), 1)
        return p
    }

    private static func computeStyleParameters(
        style: LiquidMixTransitionStyle,
        isBeatMatched: Bool,
        t: Double,
        gatePhaseRad: Double
    ) -> MixerFrameParams {
        var p = MixerFrameParams()
        switch style {
        case .mashupVocalOverBeat:
            if t < 0.34 {
                let st = t / 0.34
                p.lowOut = Float(cos(st * .pi * 0.5))
                p.highOut = 1.0 - Float(0.68 * st)
                p.hpfOutHz = Float(24.0 * pow((isBeatMatched ? 420.0 : 900.0) / 24.0, st))
                p.lowIn = Float(sin(st * .pi * 0.5))
                p.highIn = Float(0.96 * sin(st * .pi * 0.5))
                p.hpfInHz = Float(480.0 * pow(20.0 / 480.0, st))
                p.midDuckIn = 0.72
                p.vocOutGain = 1.0; p.vocInGain = 0.0
                p.vocEchoSendOut = Float(0.16 * st); p.vocEchoWetOut = Float(0.14 * st)
                p.echoSendOut = Float(0.22 * sin(st * .pi)); p.echoWetOut = Float(0.18 * st)
            } else if t < 0.72 {
                let bt = (t - 0.34) / 0.38
                p.lowOut = 0.0
                p.highOut = isBeatMatched ? Float(0.32 * max(0.0, 1.0 - bt * 1.4)) : 0.0
                p.hpfOutHz = 420.0 + Float(1600.0 * bt)
                p.lowIn = 1.0; p.highIn = 1.0; p.hpfInHz = 20.0
                p.midDuckIn = 0.72 + Float(0.08 * bt)
                p.vocOutGain = bt < 0.78 ? 1.0 : Float(cos(((bt - 0.78) / 0.22) * .pi * 0.5))
                p.vocInGain = 0.0
                p.vocEchoSendOut = bt < 0.90 ? 0.16 + Float(0.66 * bt * bt) : 0.82 * Float((1.0 - bt) / 0.10)
                p.vocEchoWetOut = 0.14 + Float(0.48 * bt)
                p.echoWetOut = Float(0.18 * max(0.0, 1.0 - bt * 2.0))
            } else {
                let et = (t - 0.72) / 0.28
                p.lowOut = 0; p.highOut = 0; p.lowIn = 1; p.highIn = 1
                p.midDuckIn = 0.80 + Float(0.20 * et)
                p.vocOutGain = 0
                let inFrac = min(max((et - 0.07) / 0.35, 0.0), 1.0)
                p.vocInGain = Float(sin(inFrac * .pi * 0.5))
                p.vocEchoSendOut = 0
                p.vocEchoWetOut = 0.62 * Float(cos(et * .pi * 0.5))
            }

        case .mashupStemBridge:
            if t < 0.38 {
                let st = t / 0.38
                p.lowOut = Float(0.95 - 0.35 * st)
                p.highOut = Float(0.94 - 0.36 * st)
                p.lpfOutHz = Float(16000.0 * pow(900.0 / 16000.0, st))
                p.lowIn = 0; p.highIn = Float(0.86 * sin(st * .pi * 0.5))
                p.hpfInHz = Float(2000.0 * pow(180.0 / 2000.0, st))
                p.midDuckIn = 0.66
                p.vocOutGain = 1; p.vocInGain = 0
                p.vocEchoSendOut = Float(0.26 * st); p.vocEchoWetOut = Float(0.20 * st)
                p.echoSendOut = Float(0.34 * st); p.echoWetOut = Float(0.24 * st)
            } else if t < 0.72 {
                let bt = (t - 0.38) / 0.34
                let swapT = min(bt / 0.38, 1.0)
                p.lowOut = Float(0.60 * cos(swapT * .pi * 0.5))
                p.highOut = Float(0.58 * cos(bt * .pi * 0.5))
                p.lpfOutHz = Float(900.0 * pow(260.0 / 900.0, bt))
                p.lowIn = Float(sin(swapT * .pi * 0.5))
                p.highIn = 0.86 + Float(0.14 * bt)
                p.hpfInHz = Float(180.0 * pow(20.0 / 180.0, bt))
                p.midDuckIn = 0.66 + Float(0.16 * bt)
                p.vocOutGain = bt < 0.72 ? 1.0 : Float(cos(((bt - 0.72) / 0.28) * .pi * 0.5))
                p.vocInGain = 0
                p.vocEchoSendOut = bt < 0.88 ? 0.26 + Float(0.50 * bt) : 0.76 * Float((1.0 - bt) / 0.12)
                p.vocEchoWetOut = 0.20 + Float(0.38 * bt)
                p.echoSendOut = 0.34 * Float(1.0 - bt)
                p.echoWetOut = 0.24 * Float(1.0 - bt * 0.5)
            } else {
                let et = (t - 0.72) / 0.28
                p.lowOut = 0; p.highOut = 0; p.lpfOutHz = 260; p.lowIn = 1; p.highIn = 1
                p.midDuckIn = 0.82 + Float(0.18 * et)
                p.vocOutGain = 0
                let inFrac = min(max((et - 0.06) / 0.36, 0.0), 1.0)
                p.vocInGain = Float(sin(inFrac * .pi * 0.5))
                p.vocEchoWetOut = 0.58 * Float(cos(et * .pi * 0.5))
                p.echoWetOut = 0.12 * Float(1.0 - et)
            }

        case .mashupReverseOverBeat:
            if t < 0.44 {
                let st = t / 0.44
                p.lowOut = Float(1.0 - 0.28 * st)
                p.highOut = Float(1.0 - 0.18 * st)
                p.lowIn = Float(0.20 * st * st)
                p.highIn = Float(0.75 * sin(st * .pi * 0.5))
                p.hpfInHz = Float(480.0 * pow(85.0 / 480.0, st))
                p.midDuckIn = 0.72
                p.vocOutGain = t < 0.05 ? Float(cos((t / 0.05) * .pi * 0.5)) : 0
                p.vocInGain = t < 0.07 ? 0 : Float(sin(min(max((t - 0.07) / 0.08, 0.0), 1.0) * .pi * 0.5))
                p.vocEchoSendOut = (t >= 0.01 && t < 0.05) ? 0.65 : 0
                p.vocEchoWetOut = t < 0.22 ? Float(0.42 * (1.0 - t / 0.22)) : 0
            } else if t < 0.56 {
                let dt = (t - 0.44) / 0.12
                p.lowOut = Float(0.72 * cos(dt * .pi * 0.5))
                p.highOut = Float(0.82 * cos(dt * .pi * 0.45))
                p.lpfOutHz = Float(16000.0 * pow(520.0 / 16000.0, dt))
                p.lowIn = 0.20 + Float(0.80 * sin(dt * .pi * 0.5))
                p.highIn = 0.75 + 0.25 * Float(dt)
                p.hpfInHz = Float(85.0 * pow(20.0 / 85.0, dt))
                p.midDuckIn = 0.72 + 0.28 * Float(dt)
                p.vocOutGain = 0; p.vocInGain = 1
                p.echoSendOut = Float(0.26 * dt); p.echoWetOut = Float(0.18 * dt)
            } else {
                let et = (t - 0.56) / 0.44
                p.lowOut = 0; p.highOut = Float(0.24 * cos(et * .pi * 0.5)); p.lpfOutHz = 420
                p.lowIn = 1; p.highIn = 1; p.vocOutGain = 0; p.vocInGain = 1
                p.echoSendOut = 0.26 * Float(1.0 - et); p.echoWetOut = 0.18 * Float(1.0 - et)
            }

        case .vocalSafeCut:
            if t < 0.42 {
                let st = t / 0.42
                p.lowOut = Float(0.92 * cos(st * .pi * 0.45))
                p.highOut = 0.94 - Float(0.26 * st)
                p.hpfOutHz = Float(50.0 * pow(1250.0 / 50.0, st))
                p.lowIn = 0; p.highIn = Float(0.52 * sin(st * .pi * 0.5))
                p.hpfInHz = Float(1800.0 * pow(420.0 / 1800.0, st))
                p.midDuckIn = 0.60
                p.vocOutGain = 1; p.vocInGain = 0
                p.vocEchoSendOut = 0.18 + Float(0.42 * st); p.vocEchoWetOut = 0.12 + Float(0.34 * st)
                p.echoSendOut = Float(0.34 * st); p.echoWetOut = Float(0.24 * st)
            } else if t < 0.56 {
                let dt = (t - 0.42) / 0.14
                p.lowOut = Float(0.14 * (1.0 - min(1.0, dt * 2.5)))
                p.highOut = Float(0.68 * cos(dt * .pi * 0.5))
                p.hpfOutHz = 1250 + Float(1800.0 * dt)
                p.lowIn = Float(sin(dt * .pi * 0.5))
                p.highIn = 0.52 + Float(0.48 * sin(dt * .pi * 0.5))
                p.hpfInHz = Float(420.0 * pow(20.0 / 420.0, dt))
                p.midDuckIn = 0.60 + 0.25 * Float(dt)
                p.vocOutGain = dt < 0.45 ? Float(cos((dt / 0.45) * .pi * 0.5)) : 0
                p.vocInGain = dt > 0.60 ? Float(sin(((dt - 0.60) / 0.40) * .pi * 0.35)) : 0
                p.vocEchoSendOut = dt < 0.45 ? 0.72 : 0; p.vocEchoWetOut = 0.62
                p.echoSendOut = 0.34 * Float(1.0 - dt); p.echoWetOut = 0.30
            } else {
                let et = (t - 0.56) / 0.44
                p.lowOut = 0; p.highOut = 0; p.hpfOutHz = 3050; p.lowIn = 1; p.highIn = 1
                p.midDuckIn = 0.85 + 0.15 * Float(et)
                p.vocOutGain = 0; p.vocInGain = Float(sin(min(max(0.28 + et * 0.72, 0.0), 1.0) * .pi * 0.5))
                p.vocEchoWetOut = 0.62 * Float(cos(et * .pi * 0.5))
                p.echoWetOut = 0.30 * Float(1.0 - et)
            }

        case .quickDropCut:
            if t < 0.48 {
                let st = t / 0.48
                p.lowOut = 0.96 - Float(0.34 * st); p.highOut = 1.0 - Float(0.14 * st)
                p.hpfOutHz = 35 + Float(680.0 * st * st)
                p.lowIn = st < 0.72 ? 0 : Float(0.48 * ((st - 0.72) / 0.28))
                p.highIn = Float(0.80 * st); p.hpfInHz = 950 - Float(890.0 * st)
                p.vocOutGain = st < 0.84 ? 1.0 : Float(cos(((st - 0.84) / 0.16) * .pi * 0.5))
                p.vocInGain = 0
                p.vocEchoSendOut = st < 0.92 ? 0.68 * Float(st) : 0; p.vocEchoWetOut = 0.42 * Float(st)
                p.echoSendOut = 0.52 * Float(st); p.echoWetOut = 0.32 * Float(st)
                p.reverbWash = 0.36 * Float(st)
            } else {
                let et = (t - 0.48) / 0.52
                p.lowOut = Float(0.66 * pow(1.0 - et, 1.35))
                p.highOut = Float(0.86 * cos(et * .pi * 0.5))
                p.hpfOutHz = 80 + Float(190.0 * et)
                p.lowIn = min(1.20, Float(0.95 + 0.25 * max(0.0, 1.0 - et * 2.2)))
                p.highIn = Float(0.88 + 0.12 * sin(et * .pi * 0.5))
                p.hpfInHz = 20
                p.vocOutGain = 0
                p.vocInGain = et < 0.04 ? 0 : Float(sin(min(max((et - 0.04) / 0.38, 0.0), 1.0) * .pi * 0.5))
                p.vocEchoWetOut = 0.54 * Float(1.0 - et)
                p.echoSendOut = 0.56 * Float(1.0 - et); p.echoWetOut = 0.58 * Float(1.0 - et * 0.90)
                p.reverbWash = 0.52 * Float(cos(et * .pi * 0.48))
            }

        case .tapeStopDrop:
            if t < 0.44 {
                let st = t / 0.44
                p.lowOut = 0.95 - Float(0.20 * st); p.highOut = 0.95; p.hpfOutHz = 30 + Float(420.0 * st)
                p.lowIn = 0; p.highIn = Float(0.42 * st); p.hpfInHz = 2200 - Float(1200.0 * st)
                p.vocOutGain = 1; p.vocInGain = 0
                p.vocEchoSendOut = 0.36 * Float(st); p.vocEchoWetOut = 0.26 * Float(st)
                p.echoSendOut = 0.45 * Float(st); p.echoWetOut = 0.25 * Float(st)
            } else if t < 0.58 {
                let bt = (t - 0.44) / 0.14
                p.lowOut = Float(0.75 * cos(bt * .pi * 0.5)); p.highOut = Float(0.95 * cos(bt * .pi * 0.5))
                p.hpfOutHz = 450 + Float(900.0 * bt)
                p.lowIn = Float(0.55 * sin(bt * .pi * 0.5)); p.highIn = Float(0.42 + 0.58 * bt)
                p.hpfInHz = 1000 * Float(1.0 - bt) + 20
                p.vocOutGain = Float(cos(bt * .pi * 0.5)); p.vocInGain = Float(0.35 * bt)
                p.vocEchoSendOut = 0.36 * Float(1.0 - bt); p.vocEchoWetOut = 0.42
                p.echoSendOut = 0.45 * Float(1.0 - bt); p.echoWetOut = 0.46
            } else {
                let et = (t - 0.58) / 0.42
                p.lowOut = 0; p.highOut = 0
                p.lowIn = 0.55 + Float(0.45 * sin(min(1.0, et * 2.5) * .pi * 0.5)); p.highIn = 1
                p.vocOutGain = 0; p.vocInGain = 0.35 + Float(0.65 * sin(et * .pi * 0.5))
                p.vocEchoWetOut = 0.42 * Float(1.0 - et); p.echoWetOut = 0.46 * Float(1.0 - et)
            }

        case .filterEchoSweep:
            if t < 0.50 {
                let st = t / 0.50
                p.lowOut = Float(cos(st * .pi * 0.32)); p.highOut = 0.94 - Float(0.16 * st)
                p.lpfOutHz = Float(14500.0 * pow(1020.0 / 14500.0, st))
                p.lowIn = 0; p.highIn = Float(0.86 * sin(st * .pi * 0.5))
                p.hpfInHz = Float(3200.0 * pow(160.0 / 3200.0, st))
                p.midDuckIn = 0.72 + Float(0.14 * st)
                p.vocOutGain = st < 0.84 ? 1.0 : Float(cos(((st - 0.84) / 0.16) * .pi * 0.5)); p.vocInGain = 0
                p.vocEchoSendOut = st < 0.94 ? 0.64 * Float(st) : 0; p.vocEchoWetOut = 0.44 * Float(st)
                p.echoSendOut = 0.46 * Float(sin(st * .pi * 0.5)); p.echoWetOut = 0.42 * Float(st)
            } else {
                let et = (t - 0.50) / 0.50
                let dropFast = isBeatMatched ? et : min(1.0, et * 3.0)
                p.lowOut = Float(0.54 * cos(dropFast * .pi * 0.5)); p.highOut = Float(0.78 * cos(dropFast * .pi * 0.5))
                p.lpfOutHz = Float(1020.0 * pow(240.0 / 1020.0, dropFast))
                p.lowIn = Float(sin(min(1.0, isBeatMatched ? et : et * 2.2) * .pi * 0.5))
                p.highIn = Float(0.86 + 0.14 * sin(et * .pi * 0.5))
                p.hpfInHz = Float(160.0 * pow(20.0 / 160.0, min(1.0, et * 1.8)))
                p.midDuckIn = 0.86 + Float(0.14 * et)
                p.vocOutGain = 0; p.vocInGain = et < 0.08 ? 0 : Float(sin(min(max((et - 0.08) / 0.45, 0.0), 1.0) * .pi * 0.5))
                p.vocEchoWetOut = 0.52 * Float(cos(et * .pi * 0.45))
                p.echoSendOut = 0.42 * Float(1.0 - et); p.echoWetOut = 0.46 * Float(1.0 - et * 0.85)
            }

        case .rhythmicBeatGate:
            let gateWave = 0.5 + 0.5 * cos(gatePhaseRad)
            let gateDepth = t < 0.25 ? 0.82 * (t / 0.25) : 0.82
            let gateEnv = Float(1.0 - gateDepth * (1.0 - gateWave))
            if t < 0.50 {
                let st = t / 0.50
                p.lowOut = Float(0.92 * Double(gateEnv) * (1.0 - 0.50 * st))
                p.highOut = 0.95 * gateEnv
                p.hpfOutHz = Float(70.0 * pow(900.0 / 70.0, st))
                p.lowIn = 0; p.highIn = Float(0.84 * st)
                p.hpfInHz = Float(2600.0 * pow(180.0 / 2600.0, st))
                p.midDuckIn = 0.72 + Float(0.14 * st)
                p.vocOutGain = st < 0.84 ? 1.0 : Float(cos(((st - 0.84) / 0.16) * .pi * 0.5)); p.vocInGain = 0
                p.vocEchoSendOut = st < 0.94 ? 0.58 * Float(st) : 0; p.vocEchoWetOut = 0.40 * Float(st)
                p.echoSendOut = 0.40 * Float(st); p.echoWetOut = 0.34 * Float(st)
            } else {
                let et = (t - 0.50) / 0.50
                let swapFade = min(et / 0.20, 1.0)
                p.lowOut = Float(0.46 * Double(gateEnv) * cos(swapFade * .pi * 0.5))
                p.highOut = Float(0.95 * Double(gateEnv) * cos(et * .pi * 0.5))
                p.hpfOutHz = Float(900.0 * pow(3200.0 / 900.0, et))
                p.lowIn = Float(sin(min(1.0, et * 1.6) * .pi * 0.5))
                p.highIn = Float(0.84 + 0.16 * sin(et * .pi * 0.5))
                p.hpfInHz = Float(180.0 * pow(20.0 / 180.0, et))
                p.midDuckIn = 0.86 + Float(0.14 * et)
                p.vocOutGain = 0; p.vocInGain = et < 0.08 ? 0 : Float(sin(min(max((et - 0.08) / 0.45, 0.0), 1.0) * .pi * 0.5))
                p.vocEchoWetOut = 0.44 * Float(1.0 - et * 0.7)
                p.echoSendOut = 0.38 * Float(1.0 - et); p.echoWetOut = 0.36 * Float(1.0 - et * 0.8)
            }

        case .atmosphericEchoFade:
            p.lowOut = Float(cos(t * .pi * 0.5)); p.highOut = p.lowOut
            p.lowIn = Float(sin(t * .pi * 0.5)); p.highIn = p.lowIn
            p.lpfOutHz = t > 0.15 ? Float(16000.0 * pow(520.0 / 16000.0, (t - 0.15) / 0.85)) : 16000
            p.lpfInHz = t < 0.45 ? Float(1800.0 * pow(20000.0 / 1800.0, t / 0.45)) : 20000
            p.vocOutGain = t < 0.38 ? 1.0 : (t < 0.48 ? Float(cos(((t - 0.38) / 0.10) * .pi * 0.5)) : 0)
            p.vocInGain = t < 0.52 ? 0 : Float(sin(min(max((t - 0.52) / 0.35, 0.0), 1.0) * .pi * 0.5))
            p.vocEchoSendOut = t < 0.46 ? 0.25 + 0.55 * Float(t / 0.46) : 0
            p.vocEchoWetOut = 0.56 * Float(sin(min(max(t * 1.05, 0.0), 1.0) * .pi))
            p.echoSendOut = 0.38 * Float(1.0 - t * 0.7)
            p.echoWetOut = 0.34 * Float(sin(min(max(t * 1.1, 0.0), 1.0) * .pi))

        case .auto, .beatLockBlend, .instrumentalLoopBridge:
            if t < 0.35 {
                let st = t / 0.35
                p.highOut = 0.96 - Float(0.10 * st); p.lowOut = 0.96 - Float(0.20 * st)
                p.highIn = Float(0.82 * sin(st * .pi * 0.45)); p.lowIn = 0
                p.hpfInHz = Float(1800.0 * pow(180.0 / 1800.0, st))
                p.midDuckIn = 0.72 + Float(0.14 * st)
                p.vocOutGain = 1; p.vocInGain = 0
                if style == .instrumentalLoopBridge {
                    p.hpfOutHz = 60 + Float(180.0 * st)
                    p.echoSendOut = 0.30 * Float(st); p.echoWetOut = 0.24 * Float(st)
                }
            } else if t < 0.65 {
                let bt = (t - 0.35) / 0.30
                p.highOut = Float(0.86 * cos(bt * .pi * 0.42))
                p.highIn = Float(0.82 * sin(0.45 * .pi) + (1.0 - 0.82 * sin(0.45 * .pi)) * bt)
                p.lowOut = Float(0.76 * cos(bt * .pi * 0.5))
                p.lowIn = Float(sin(bt * .pi * 0.5))
                p.hpfOutHz = Float(180.0 * pow(780.0 / 180.0, bt))
                p.hpfInHz = Float(180.0 * pow(20.0 / 180.0, bt))
                p.midDuckIn = 0.86 + Float(0.14 * bt)
                p.vocOutGain = bt < 0.35 ? 1.0 : (bt < 0.62 ? Float(cos(((bt - 0.35) / 0.27) * .pi * 0.5)) : 0)
                p.vocInGain = bt > 0.72 ? Float(sin(((bt - 0.72) / 0.28) * .pi * 0.35)) : 0
                p.vocEchoSendOut = bt < 0.60 ? 0.56 * Float(min(1.0, bt / 0.50)) : 0
                p.vocEchoWetOut = 0.44
                let baseE: Float = style == .instrumentalLoopBridge ? 0.38 : 0.26
                let baseW: Float = style == .instrumentalLoopBridge ? 0.34 : 0.22
                p.echoSendOut = baseE * Float(bt); p.echoWetOut = baseW * Float(bt)
            } else {
                let et = (t - 0.65) / 0.35
                p.lowOut = 0; p.highOut = Float(0.214 * cos(et * .pi * 0.5))
                p.lowIn = 1; p.highIn = 1
                p.hpfOutHz = Float(780.0 * pow(2800.0 / 780.0, et))
                p.vocOutGain = 0; p.vocInGain = Float(sin(min(max(0.28 + et * 0.72, 0.0), 1.0) * .pi * 0.5))
                p.vocEchoWetOut = 0.44 * Float(cos(et * .pi * 0.5))
                p.echoSendOut = 0.36 * Float(1.0 - et)
                let baseW: Float = style == .instrumentalLoopBridge ? 0.38 : 0.30
                p.echoWetOut = baseW * Float(cos(et * .pi * 0.5))
            }
        }
        return p
    }
}
