import Foundation

// MARK: - Stereo Biquad Filter

public final class StereoBiquad {
    private let channels: Int
    private var z1: [Double]
    private var z2: [Double]
    private var b0: Double = 1
    private var b1: Double = 0
    private var b2: Double = 0
    private var a1: Double = 0
    private var a2: Double = 0

    public init(channels: Int = 2) {
        self.channels = max(1, channels)
        self.z1 = [Double](repeating: 0, count: self.channels)
        self.z2 = [Double](repeating: 0, count: self.channels)
    }

    public func setLowPass(sampleRate: Double, freqHz: Double, q: Double = 0.7071) {
        let f = min(max(freqHz, 20.0), sampleRate * 0.46)
        let w0 = 2.0 * .pi * f / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / (2.0 * max(0.2, q))
        let rawB0 = (1.0 - cosW0) * 0.5
        let rawB1 = 1.0 - cosW0
        let rawB2 = rawB0
        let a0 = 1.0 + alpha
        b0 = rawB0 / a0; b1 = rawB1 / a0; b2 = rawB2 / a0
        a1 = (-2.0 * cosW0) / a0; a2 = (1.0 - alpha) / a0
    }

    public func setHighPass(sampleRate: Double, freqHz: Double, q: Double = 0.7071) {
        let f = min(max(freqHz, 15.0), sampleRate * 0.45)
        let w0 = 2.0 * .pi * f / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / (2.0 * max(0.2, q))
        let rawB0 = (1.0 + cosW0) * 0.5
        let rawB1 = -(1.0 + cosW0)
        let rawB2 = rawB0
        let a0 = 1.0 + alpha
        b0 = rawB0 / a0; b1 = rawB1 / a0; b2 = rawB2 / a0
        a1 = (-2.0 * cosW0) / a0; a2 = (1.0 - alpha) / a0
    }

    public func setPeakingEq(sampleRate: Double, freqHz: Double, q: Double, gainDb: Double) {
        let f = min(max(freqHz, 60.0), sampleRate * 0.45)
        let a = pow(10.0, min(max(gainDb, -18.0), 12.0) / 40.0)
        let w0 = 2.0 * .pi * f / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / (2.0 * max(0.3, q))
        let rawB0 = 1.0 + alpha * a
        let rawB1 = -2.0 * cosW0
        let rawB2 = 1.0 - alpha * a
        let a0 = 1.0 + alpha / a
        b0 = rawB0 / a0; b1 = rawB1 / a0; b2 = rawB2 / a0
        a1 = (-2.0 * cosW0) / a0; a2 = (1.0 - alpha / a) / a0
    }

    @inline(__always)
    public func process(channel: Int, input: Double) -> Double {
        let out = b0 * input + z1[channel]
        z1[channel] = b1 * input - a1 * out + z2[channel]
        z2[channel] = b2 * input - a2 * out
        return out
    }
}

// MARK: - 24 dB/oct Linkwitz-Riley Crossover + DJ HPF/LPF + Vocal Pocket EQ

public final class DeckBassCrossover {
    private let sampleRate: Double
    private let channels: Int
    private let lp1: StereoBiquad
    private let lp2: StereoBiquad
    private let hp1: StereoBiquad
    private let hp2: StereoBiquad
    private let djHpf: StereoBiquad
    private let djLpf: StereoBiquad
    private let vocalPocketEq: StereoBiquad
    private var inEnv: [Double]
    private let envDecay: Double
    private var lastHpfHz: Double = 20.0
    private var lastLpfHz: Double = 20000.0
    private var lastPocketGain: Double = 1.0

    public init(sampleRate: Int, channels: Int = 2, crossoverHz: Double = 155.0) {
        let sr = Double(max(8000, sampleRate))
        let ch = max(1, channels)
        self.sampleRate = sr
        self.channels = ch
        self.inEnv = [Double](repeating: 0, count: ch)
        self.envDecay = exp(-1.0 / (0.015 * sr))

        self.lp1 = StereoBiquad(channels: ch)
        self.lp2 = StereoBiquad(channels: ch)
        self.hp1 = StereoBiquad(channels: ch)
        self.hp2 = StereoBiquad(channels: ch)
        lp1.setLowPass(sampleRate: sr, freqHz: crossoverHz)
        lp2.setLowPass(sampleRate: sr, freqHz: crossoverHz)
        hp1.setHighPass(sampleRate: sr, freqHz: crossoverHz)
        hp2.setHighPass(sampleRate: sr, freqHz: crossoverHz)

        self.djHpf = StereoBiquad(channels: ch)
        djHpf.setHighPass(sampleRate: sr, freqHz: 20.0)
        self.djLpf = StereoBiquad(channels: ch)
        djLpf.setLowPass(sampleRate: sr, freqHz: 20000.0)
        self.vocalPocketEq = StereoBiquad(channels: ch)
        vocalPocketEq.setPeakingEq(sampleRate: sr, freqHz: 1150.0, q: 0.90, gainDb: 0.0)
    }

    public func processFrame(
        _ l: inout Float,
        _ r: inout Float,
        lowGain: Float,
        highGain: Float,
        djHighPassHz: Float = 20.0,
        midDuckGain: Float = 1.0,
        djLowPassHz: Float = 20000.0,
        bypassWhenUnity: Bool = true
    ) {
        if bypassWhenUnity &&
            abs(lowGain - 1.0) < 1e-4 &&
            abs(highGain - 1.0) < 1e-4 &&
            djHighPassHz <= 22.0 &&
            djLowPassHz >= 18500.0 &&
            abs(midDuckGain - 1.0) < 1e-4 {
            return
        }

        let hpfHz = Double(djHighPassHz)
        if abs(hpfHz - lastHpfHz) > max(1.5, lastHpfHz * 0.015) {
            lastHpfHz = hpfHz
            var hpfQ = 0.7071
            if hpfHz > 45.0 {
                let depth = min(max(log(hpfHz / 45.0) / log(1400.0 / 45.0), 0.0), 1.0)
                hpfQ = 0.7071 + 0.10 * sin(depth * .pi * 0.85)
            }
            djHpf.setHighPass(sampleRate: sampleRate, freqHz: max(20.0, hpfHz), q: hpfQ)
        }

        let lpfHz = Double(djLowPassHz)
        if abs(lpfHz - lastLpfHz) > max(12.0, lastLpfHz * 0.015) {
            lastLpfHz = lpfHz
            var lpfQ = 0.7071
            if lpfHz < 15000.0 {
                let depth = min(max(log(15000.0 / max(250.0, lpfHz)) / log(15000.0 / 350.0), 0.0), 1.0)
                lpfQ = 0.7071 + 0.09 * sin(depth * .pi * 0.85)
            }
            djLpf.setLowPass(sampleRate: sampleRate, freqHz: min(20000.0, lpfHz), q: lpfQ)
        }

        if abs(Double(midDuckGain) - lastPocketGain) > 0.015 {
            lastPocketGain = Double(midDuckGain)
            let db = midDuckGain < 0.995 ? 20.0 * log10(min(max(Double(midDuckGain), 0.30), 1.0)) : 0.0
            vocalPocketEq.setPeakingEq(sampleRate: sampleRate, freqHz: 1150.0, q: 0.90, gainDb: db)
        }

        let maxBandGain = max(lowGain, highGain)
        let splitMix = maxBandGain > 1e-5 ? Double(abs(highGain - lowGain) / maxBandGain) : 0.0
        let hpfMix = min(max((hpfHz - 22.0) / 18.0, 0.0), 1.0)
        let lpfMix = min(max((19200.0 - lpfHz) / 2200.0, 0.0), 1.0)
        let filterActivity = max(splitMix, max(hpfMix, lpfMix))

        l = Float(processSample(channel: 0, raw: Double(l), lowGain: Double(lowGain), highGain: Double(highGain), maxBandGain: Double(maxBandGain), splitMix: splitMix, hpfMix: hpfMix, lpfMix: lpfMix, filterActivity: filterActivity))
        if channels > 1 {
            r = Float(processSample(channel: 1, raw: Double(r), lowGain: Double(lowGain), highGain: Double(highGain), maxBandGain: Double(maxBandGain), splitMix: splitMix, hpfMix: hpfMix, lpfMix: lpfMix, filterActivity: filterActivity))
        }
    }

    @inline(__always)
    private func processSample(
        channel ch: Int,
        raw: Double,
        lowGain: Double,
        highGain: Double,
        maxBandGain: Double,
        splitMix: Double,
        hpfMix: Double,
        lpfMix: Double,
        filterActivity: Double
    ) -> Double {
        let x = raw.isFinite ? raw : 0.0
        inEnv[ch] = max(abs(x), inEnv[ch] * envDecay)

        let low = lp2.process(channel: ch, input: lp1.process(channel: ch, input: x))
        let high = hp2.process(channel: ch, input: hp1.process(channel: ch, input: x))
        let lr4 = low * lowGain + high * highGain
        let flat = x * (0.5 * (lowGain + highGain))
        var combined = flat * (1.0 - splitMix) + lr4 * splitMix

        let hpfSample = djHpf.process(channel: ch, input: combined)
        if hpfMix > 0.0 {
            combined = combined * (1.0 - hpfMix) + hpfSample * hpfMix
        }

        let lpfSample = djLpf.process(channel: ch, input: combined)
        if lpfMix > 0.0 {
            combined = combined * (1.0 - lpfMix) + lpfSample * lpfMix
        }

        if lastPocketGain < 0.99 {
            combined = vocalPocketEq.process(channel: ch, input: combined)
        }

        if filterActivity > 1e-3 && maxBandGain > 1e-4 {
            let ceilVal = max(1e-4, min(0.98, inEnv[ch] * 1.01) * maxBandGain)
            let knee = 0.90 * ceilVal
            let absC = abs(combined)
            if absC > knee && ceilVal > knee {
                let span = ceilVal - knee
                let sign: Double = combined >= 0 ? 1.0 : -1.0
                let guarded = sign * (knee + span * tanh((absC - knee) / span))
                combined = combined * (1.0 - filterActivity) + guarded * filterActivity
            }
        }
        return combined
    }
}

// MARK: - Beat Loop Player

public final class BeatLoopPlayer {
    private let buffer: [Float]
    private let loopFrames: Int
    private let spliceFrames: Int
    private var readPos: Double = 0.0
    private var rate: Double = 1.0

    public init(capturedInterleaved: [Float], sampleRate: Int) {
        let availableFrames = max(1, capturedInterleaved.count / 2)
        self.loopFrames = max(sampleRate / 2, availableFrames)
        self.spliceFrames = min(self.loopFrames / 8, Int(Double(sampleRate) * 0.018))
        var copy = [Float](repeating: 0, count: self.loopFrames * 2)
        let n = min(capturedInterleaved.count, copy.count)
        copy.replaceSubrange(0..<n, with: capturedInterleaved[0..<n])
        self.buffer = copy
    }

    public func setRate(_ newRate: Double) {
        rate = min(max(newRate, 0.88), 1.12)
    }

    public func readFrame() -> (l: Float, r: Float) {
        var idx1 = Int(floor(readPos)) % loopFrames
        if idx1 < 0 { idx1 += loopFrames }
        let idx0 = (idx1 - 1 + loopFrames) % loopFrames
        let idx2 = (idx1 + 1) % loopFrames
        let idx3 = (idx1 + 2) % loopFrames
        let frac = Float(readPos - floor(readPos))

        let distFromEnd = loopFrames - 1 - idx1
        var spliceAlpha: Float = 0.0
        var spliceIdx = 0
        if spliceFrames > 0 && distFromEnd < spliceFrames {
            spliceAlpha = 1.0 - Float(distFromEnd) / Float(spliceFrames)
            spliceIdx = (spliceFrames - 1 - distFromEnd) % loopFrames
        }

        func sample(ch: Int) -> Float {
            var s = WsolaTimeStretch.cubicHermite(
                buffer[idx0 * 2 + ch],
                buffer[idx1 * 2 + ch],
                buffer[idx2 * 2 + ch],
                buffer[idx3 * 2 + ch],
                frac
            )
            if spliceAlpha > 0 {
                let head = buffer[spliceIdx * 2 + ch]
                s = s * (1 - spliceAlpha) + head * spliceAlpha
            }
            return s
        }

        let res = (sample(ch: 0), sample(ch: 1))
        readPos = (readPos + rate).truncatingRemainder(dividingBy: Double(loopFrames))
        return res
    }
}

// MARK: - Ping-Pong Dub Echo Tail

public final class BeatEchoTail {
    private var delayLeft: [Float]
    private var delayRight: [Float]
    private let framesL: Int
    private let framesR: Int
    private let toneLpf: StereoBiquad
    private let sendHpf: StereoBiquad
    private var posL = 0
    private var posR = 0

    public init(sampleRate: Int, beatPeriodSec: Double) {
        let delayL = min(max(beatPeriodSec * 0.75, 0.22), 0.65)
        let delayR = min(max(beatPeriodSec * 0.50, 0.16), 0.50)
        self.framesL = max(1024, Int(Double(sampleRate) * delayL))
        self.framesR = max(1024, Int(Double(sampleRate) * delayR))
        self.delayLeft = [Float](repeating: 0, count: framesL)
        self.delayRight = [Float](repeating: 0, count: framesR)
        self.toneLpf = StereoBiquad(channels: 2)
        self.toneLpf.setLowPass(sampleRate: Double(sampleRate), freqHz: 4400.0)
        self.sendHpf = StereoBiquad(channels: 2)
        self.sendHpf.setHighPass(sampleRate: Double(sampleRate), freqHz: 240.0)
    }

    public func processFrame(_ l: inout Float, _ r: inout Float, sendAmount: Float, wetLevel: Float, dryGain: Float = 1.0) {
        let inL = l.isFinite ? l : 0
        let inR = r.isFinite ? r : 0
        let tapL = delayLeft[posL].isFinite ? delayLeft[posL] : 0
        let tapR = delayRight[posR].isFinite ? delayRight[posR] : 0

        let hpL = Float(sendHpf.process(channel: 0, input: Double(inL)))
        let hpR = Float(sendHpf.process(channel: 1, input: Double(inR)))
        let fbL = (hpL.isFinite ? hpL : 0) * sendAmount + tapR * 0.44
        let fbR = (hpR.isFinite ? hpR : 0) * sendAmount + tapL * 0.44
        let nextL = toneLpf.process(channel: 0, input: Double(fbL))
        let nextR = toneLpf.process(channel: 1, input: Double(fbR))
        delayLeft[posL] = nextL.isFinite ? Float(0.76 * tanh(nextL / 0.76)) : 0
        delayRight[posR] = nextR.isFinite ? Float(0.76 * tanh(nextR / 0.76)) : 0

        let scaledWet = wetLevel * 0.58
        let duckedDry = dryGain * (1.0 - 0.18 * min(max(scaledWet, 0), 0.6))
        let outL = inL * duckedDry + tapL * scaledWet
        let outR = inR * duckedDry + tapR * scaledWet
        l = outL.isFinite ? outL : 0
        r = outR.isFinite ? outR : 0

        posL = (posL + 1) % framesL
        posR = (posR + 1) % framesR
    }

    public func processFramePreFader(_ l: inout Float, _ r: inout Float, sendAmount: Float, wetLevel: Float, dryGain: Float = 1.0) {
        processFrame(&l, &r, sendAmount: sendAmount, wetLevel: wetLevel, dryGain: dryGain)
    }
}

// MARK: - Stereo DJ Wash Reverb (Freeverb 8-Comb + 4-Allpass)

public final class StereoDjWashReverb {
    private static let combTunings = [1116, 1188, 1277, 1356, 1422, 1491, 1557, 1617]
    private static let allpassTunings = [556, 441, 341, 225]
    private static let feedback: Float = 0.87
    private static let damp: Float = 0.36

    private var combL: [[Float]]
    private var combR: [[Float]]
    private var combPosL = [Int](repeating: 0, count: 8)
    private var combPosR = [Int](repeating: 0, count: 8)
    private var combFiltL = [Float](repeating: 0, count: 8)
    private var combFiltR = [Float](repeating: 0, count: 8)
    private var apL: [[Float]]
    private var apR: [[Float]]
    private var apPosL = [Int](repeating: 0, count: 4)
    private var apPosR = [Int](repeating: 0, count: 4)
    private let hpA: Float
    private var hpYL: Float = 0
    private var hpXL: Float = 0
    private var hpYR: Float = 0
    private var hpXR: Float = 0

    public init(sampleRate: Int) {
        let scale = Double(sampleRate) / 44100.0
        self.combL = Self.combTunings.map { [Float](repeating: 0, count: max(16, Int(Double($0) * scale))) }
        self.combR = Self.combTunings.map { [Float](repeating: 0, count: max(16, Int(Double($0 + 23) * scale))) }
        self.apL = Self.allpassTunings.map { [Float](repeating: 0, count: max(8, Int(Double($0) * scale))) }
        self.apR = Self.allpassTunings.map { [Float](repeating: 0, count: max(8, Int(Double($0 + 23) * scale))) }

        let rc = 1.0 / (2.0 * .pi * 280.0)
        let dt = 1.0 / Double(max(8000, sampleRate))
        self.hpA = Float(rc / (rc + dt))
    }

    public func processFrame(instL: inout Float, instR: inout Float, vocL: Float, vocR: Float, wet: Float, sendScale: Float = 1.0) {
        let safeInstL = instL.isFinite ? instL : 0
        let safeInstR = instR.isFinite ? instR : 0
        let safeVocL = vocL.isFinite ? vocL : 0
        let safeVocR = vocR.isFinite ? vocR : 0
        let safeSend = sendScale.isFinite ? min(max(sendScale, 0), 1) : 0
        let safeWet = wet.isFinite ? min(max(wet, 0), 1) : 0

        let xl = (safeInstL + safeVocL) * safeSend
        let xr = (safeInstR + safeVocR) * safeSend
        hpYL = hpA * (hpYL + xl - hpXL)
        hpXL = xl
        hpYR = hpA * (hpYR + xr - hpXR)
        hpXR = xr
        let rawInL = hpYL.isFinite ? hpYL : 0
        let rawInR = hpYR.isFinite ? hpYR : 0
        if !hpYL.isFinite { hpYL = 0; hpXL = 0 }
        if !hpYR.isFinite { hpYR = 0; hpXR = 0 }
        let inL = (rawInL * 0.80 + rawInR * 0.20) * 0.085
        let inR = (rawInR * 0.80 + rawInL * 0.20) * 0.085

        var outL: Float = 0
        var outR: Float = 0
        for i in 0..<8 {
            let pl = combPosL[i]
            let yl = combL[i][pl].isFinite ? combL[i][pl] : 0
            var fl = yl * (1 - Self.damp) + combFiltL[i] * Self.damp
            if !fl.isFinite { fl = 0; combFiltL[i] = 0 } else { combFiltL[i] = fl }
            combL[i][pl] = inL + fl * Self.feedback
            combPosL[i] = (pl + 1) % combL[i].count
            outL += yl

            let pr = combPosR[i]
            let yr = combR[i][pr].isFinite ? combR[i][pr] : 0
            var fr = yr * (1 - Self.damp) + combFiltR[i] * Self.damp
            if !fr.isFinite { fr = 0; combFiltR[i] = 0 } else { combFiltR[i] = fr }
            combR[i][pr] = inR + fr * Self.feedback
            combPosR[i] = (pr + 1) % combR[i].count
            outR += yr
        }

        for i in 0..<4 {
            let pl = apPosL[i]
            let bo = apL[i][pl].isFinite ? apL[i][pl] : 0
            let o = -outL + bo
            let nw = outL + bo * 0.5
            apL[i][pl] = nw.isFinite ? nw : 0
            apPosL[i] = (pl + 1) % apL[i].count
            outL = o.isFinite ? o : 0

            let pr = apPosR[i]
            let bo2 = apR[i][pr].isFinite ? apR[i][pr] : 0
            let o2 = -outR + bo2
            let nw2 = outR + bo2 * 0.5
            apR[i][pr] = nw2.isFinite ? nw2 : 0
            apPosR[i] = (pr + 1) % apR[i].count
            outR = o2.isFinite ? o2 : 0
        }

        outL = outL / (1 + abs(outL) / 0.85)
        outR = outR / (1 + abs(outR) / 0.85)
        instL = safeInstL + (outL.isFinite ? outL * safeWet * 0.48 : 0)
        instR = safeInstR + (outR.isFinite ? outR * safeWet * 0.48 : 0)
    }
}

// MARK: - Filtered White-Noise Drop Riser

public final class DjTransitionRiser {
    private let sampleRate: Double
    private let hpf: StereoBiquad
    private let lpf: StereoBiquad
    private var rng: UInt32 = 0x5EED1073
    private var updateCounter = 0
    private var lastU = -1.0
    private var subPhase = 0.0

    public init(sampleRate: Int) {
        self.sampleRate = Double(max(8000, sampleRate))
        self.hpf = StereoBiquad(channels: 2)
        self.lpf = StereoBiquad(channels: 2)
        hpf.setHighPass(sampleRate: self.sampleRate, freqHz: 350.0, q: 1.65)
        lpf.setLowPass(sampleRate: self.sampleRate, freqHz: 1200.0, q: 1.65)
    }

    public func processFrame(
        t: Double,
        dropT: Double,
        enableSubDrop: Bool = false,
        isBeatMatched: Bool = true,
        outEnergy: Float = 0.72,
        inDropLowEnergy: Float = 0.72
    ) -> (l: Float, r: Float) {
        let energyScale = min(max(outEnergy.isFinite ? outEnergy : 0.72, 0.25), 1.0)
        let matchScale: Float = isBeatMatched ? 1.0 : 0.45
        let subScale = min(max(inDropLowEnergy.isFinite ? inDropLowEnergy : 0.72, 0.20), 1.0)
        var noiseL: Float = 0
        var noiseR: Float = 0
        if t >= dropT - 0.18 && t <= dropT + 0.05 {
            let u: Double
            let env: Float
            if t <= dropT {
                u = min(max((t - (dropT - 0.18)) / 0.18, 0.0), 1.0)
                env = Float(u * u * 0.048) * energyScale * matchScale
            } else {
                u = 1.0
                let rel = min(max((dropT + 0.05 - t) / 0.05, 0.0), 1.0)
                env = Float(rel * 0.048) * energyScale * matchScale
            }

            if (updateCounter & 63) == 0 || lastU < 0.0 {
                lastU = u
                hpf.setHighPass(sampleRate: sampleRate, freqHz: 350.0 + 2600.0 * u * u, q: 1.55)
                lpf.setLowPass(sampleRate: sampleRate, freqHz: 1100.0 + 5800.0 * u, q: 1.55)
            }
            updateCounter += 1

            let sL = hpf.process(channel: 0, input: lpf.process(channel: 0, input: nextWhite()))
            let sR = hpf.process(channel: 1, input: lpf.process(channel: 1, input: nextWhite()))
            noiseL = sL.isFinite ? Float(min(max(sL, -1.5), 1.5)) * env : 0
            noiseR = sR.isFinite ? Float(min(max(sR, -1.5), 1.5)) * env : 0
        }

        var sub: Float = 0
        if enableSubDrop && isBeatMatched && t >= dropT && t <= dropT + 0.075 {
            let uSub = (t - dropT) / 0.075
            let freq = 35.0 + 25.0 * exp(-uSub * 4.0)
            subPhase += 2.0 * .pi * freq / sampleRate
            if subPhase > .pi * 2.0 { subPhase -= .pi * 2.0 }
            let attack = min(1.0, uSub * 16.0)
            let decay = exp(-uSub * 3.1)
            sub = Float(sin(subPhase) * attack * decay * 0.22) * subScale
        } else if t < dropT {
            subPhase = 0.0
        }

        return (noiseL + sub, noiseR + sub)
    }

    private func nextWhite() -> Double {
        var x = rng
        x ^= x << 13
        x ^= x >> 17
        x ^= x << 5
        rng = x
        return (Double(x) / Double(UInt32.max)) * 2.0 - 1.0
    }
}

// MARK: - Peak-Hold Stereo Master Limiter

public final class StereoPeakHoldLimiter {
    private var env = 1.0
    private var holdSamples = 0
    private let attackCoeff: Double
    private let releaseCoeff: Double
    private let holdMaxSamples: Int
    public private(set) var peakLevel: Float = 0
    public private(set) var softClipCount: Int = 0

    public init(sampleRate: Int) {
        let sr = Double(max(8000, sampleRate))
        self.attackCoeff = 1.0 - exp(-1.0 / (0.0008 * sr))
        self.releaseCoeff = 1.0 - exp(-1.0 / (0.090 * sr))
        self.holdMaxSamples = max(64, Int(0.020 * sr))
    }

    @inline(__always)
    public func process(rawL: Float, rawR: Float) -> (l: Float, r: Float) {
        let l = rawL.isFinite ? Double(rawL) : 0.0
        let r = rawR.isFinite ? Double(rawR) : 0.0
        let absPeak = max(abs(l), abs(r))
        if Float(absPeak) > peakLevel { peakLevel = Float(absPeak) }

        let ceiling = 0.94
        let hardCeiling = 0.984
        let desiredGain = absPeak > ceiling ? ceiling / absPeak : 1.0
        if desiredGain < env {
            env += (desiredGain - env) * attackCoeff
            if absPeak * env > hardCeiling {
                env = hardCeiling / absPeak
            }
            holdSamples = holdMaxSamples
        } else if holdSamples > 0 {
            holdSamples -= 1
        } else {
            env += (1.0 - env) * releaseCoeff
        }

        let scaledL = l * env
        let scaledR = r * env
        if max(abs(scaledL), abs(scaledR)) >= hardCeiling - 1e-4 {
            softClipCount += 1
        }
        return (
            Float(min(max(scaledL, -hardCeiling), hardCeiling)),
            Float(min(max(scaledR, -hardCeiling), hardCeiling))
        )
    }
}

// MARK: - WSOLA Pitch-Preserving Time-Stretch (18ms hop / 36ms Hann COLA / +-10ms corr search)

public final class WsolaTimeStretch {
    private let fullSrc: [Float]
    private let vocSrc: [Float]?
    private let instSrc: [Float]?
    private let totalFrames: Int
    private let hs: Int
    private let w: Int
    private let search: Int
    private let win: [Float]

    private var tail: [Float]
    private var vocTail: [Float]
    private var instTail: [Float]
    private var prevCont: [Float]
    private var outFull: [Float]
    private var outVoc: [Float]
    private var outInst: [Float]
    private var outPos = 0
    private var outAvail = 0
    private var anaPos: Double = 0.0
    private var initialized = false
    private var rate: Float = 1.0
    private var targetRate: Float = 1.0
    private var rateStep: Float = 0.0
    private var rampFramesRemaining = 0
    private var isVinylBrake = false
    private var vinylBrakeStartRate: Float = 1.0
    private var vinylBrakeTargetRate: Float = 0.08
    private var vinylBrakeTotalFrames = 0
    private var vinylBrakeElapsedFrames = 0

    public var consumedSourceSeconds: Double {
        anaPos / Double(sr)
    }

    private let sr: Int

    public init(
        sampleRate: Int,
        fullInterleaved: [Float],
        vocInterleaved: [Float]? = nil,
        instInterleaved: [Float]? = nil,
        startFrame: Int = 0,
        initialRate: Float = 1.0
    ) {
        self.sr = max(8000, sampleRate)
        self.fullSrc = fullInterleaved
        self.totalFrames = fullInterleaved.count / 2
        let minStemSamples = self.totalFrames * 2
        let validVoc = (vocInterleaved?.count ?? 0) >= minStemSamples
        let validInst = (instInterleaved?.count ?? 0) >= minStemSamples
        self.vocSrc = (validVoc && validInst) ? vocInterleaved : nil
        self.instSrc = (validVoc && validInst) ? instInterleaved : nil

        let hop = min(max(Int(round(Double(self.sr) * 0.018)), 160), 2048)
        self.hs = hop
        self.w = hop * 2
        self.search = min(max(Int(round(Double(self.sr) * 0.010)), 64), 1024)
        self.win = (0..<(hop * 2)).map { i in
            0.5 * (1.0 - cosf(2.0 * .pi * Float(i) / Float(hop * 2)))
        }

        let hopSamples = hop * 2
        self.tail = [Float](repeating: 0, count: hopSamples)
        self.vocTail = [Float](repeating: 0, count: hopSamples)
        self.instTail = [Float](repeating: 0, count: hopSamples)
        self.prevCont = [Float](repeating: 0, count: hopSamples)
        self.outFull = [Float](repeating: 0, count: hopSamples)
        self.outVoc = [Float](repeating: 0, count: hopSamples)
        self.outInst = [Float](repeating: 0, count: hopSamples)
        self.anaPos = Double(min(max(0, startFrame), max(0, self.totalFrames - 1)))
        self.rate = min(max(initialRate, 0.82), 1.18)
        self.targetRate = self.rate
    }

    public func currentSourceFrame() -> Double {
        anaPos
    }

    public func rampRate(to newRate: Float, durationSeconds: Double) {
        let clamped = min(max(newRate, 0.82), 1.18)
        let frames = max(1, Int(durationSeconds * Double(sr)))
        isVinylBrake = false
        targetRate = clamped
        rateStep = (clamped - rate) / Float(frames)
        rampFramesRemaining = frames
    }

    public func rampVinylBrake(to minRate: Float = 0.08, durationSeconds: Double) {
        let clamped = min(max(minRate, 0.08), 0.90)
        let frames = max(1, Int(durationSeconds * Double(sr)))
        vinylBrakeStartRate = min(max(rate, 0.65), 1.25)
        vinylBrakeTargetRate = clamped
        vinylBrakeTotalFrames = frames
        vinylBrakeElapsedFrames = 0
        targetRate = clamped
        rampFramesRemaining = frames
        isVinylBrake = true
        // Reset WSOLA so varispeed pitch+tempo slowdown runs cleanly without artifacts.
        initialized = false
        outPos = 0
        outAvail = 0
    }

    public func nextFrame() -> (fullL: Float, fullR: Float, vocL: Float, vocR: Float, instL: Float, instR: Float, eof: Bool) {
        if isVinylBrake {
            if rampFramesRemaining > 0 && vinylBrakeTotalFrames > 0 {
                vinylBrakeElapsedFrames += 1
                let u = min(max(Float(vinylBrakeElapsedFrames) / Float(max(1, vinylBrakeTotalFrames)), 0.0), 1.0)
                // Heavy-platter turntable inertia curve: holds steady near beat, spools smoothly into drop.
                let inertia = powf(u, 2.20)
                rate = vinylBrakeStartRate * (1.0 - inertia) + vinylBrakeTargetRate * inertia
                rampFramesRemaining -= 1
                if rampFramesRemaining == 0 { rate = vinylBrakeTargetRate }
            }
            let idx = Int(anaPos)
            guard idx < totalFrames else { return (0, 0, 0, 0, 0, 0, true) }
            let nextIdx = min(totalFrames - 1, idx + 1)
            let frac = Float(anaPos - Double(idx))
            let b0 = idx * 2
            let b1 = nextIdx * 2
            let fL = fullSrc[b0] + (fullSrc[b1] - fullSrc[b0]) * frac
            let fR = fullSrc[b0 + 1] + (fullSrc[b1 + 1] - fullSrc[b0 + 1]) * frac
            let vL = vocSrc.map { $0[b0] + ($0[b1] - $0[b0]) * frac } ?? 0
            let vR = vocSrc.map { $0[b0 + 1] + ($0[b1 + 1] - $0[b0 + 1]) * frac } ?? 0
            let iL = instSrc.map { $0[b0] + ($0[b1] - $0[b0]) * frac } ?? fL
            let iR = instSrc.map { $0[b0 + 1] + ($0[b1 + 1] - $0[b0 + 1]) * frac } ?? fR
            anaPos += Double(max(0.05, rate))
            return (fL, fR, vL, vR, iL, iR, false)
        }

        if rampFramesRemaining > 0 {
            rate += rateStep
            rampFramesRemaining -= 1
            if rampFramesRemaining == 0 { rate = targetRate }
        }

        // Exact bit-pass when settled at unity rate before WSOLA initialization
        if !initialized && rampFramesRemaining == 0 && abs(rate - 1.0) < 0.0005 {
            let idx = Int(anaPos)
            guard idx < totalFrames else { return (0, 0, 0, 0, 0, 0, true) }
            anaPos += 1.0
            let b = idx * 2
            let fL = fullSrc[b], fR = fullSrc[b + 1]
            let vL = vocSrc?[b] ?? 0, vR = vocSrc?[b + 1] ?? 0
            let iL = instSrc?[b] ?? fL, iR = instSrc?[b + 1] ?? fR
            return (fL, fR, vL, vR, iL, iR, false)
        }

        if outPos >= outAvail {
            if !synthesizeHop() {
                return (0, 0, 0, 0, 0, 0, true)
            }
        }

        let b = outPos * 2
        outPos += 1
        let fL = outFull[b], fR = outFull[b + 1]
        let vL = vocSrc != nil ? outVoc[b] : 0
        let vR = vocSrc != nil ? outVoc[b + 1] : 0
        let iL = instSrc != nil ? outInst[b] : fL
        let iR = instSrc != nil ? outInst[b + 1] : fR
        return (fL, fR, vL, vR, iL, iR, false)
    }

    private func synthesizeHop() -> Bool {
        let hasStems = vocSrc != nil && instSrc != nil
        if !initialized {
            let startPos = min(max(0, Int(round(anaPos))), max(0, totalFrames - 1))
            let availHead = min(hs, totalFrames - startPos)
            guard availHead > 0 else { return false }
            outFull.replaceSubrange(0..<(availHead * 2), with: fullSrc[(startPos * 2)..<((startPos + availHead) * 2)])
            if hasStems, let vocSrc, let instSrc {
                outVoc.replaceSubrange(0..<(availHead * 2), with: vocSrc[(startPos * 2)..<((startPos + availHead) * 2)])
                outInst.replaceSubrange(0..<(availHead * 2), with: instSrc[(startPos * 2)..<((startPos + availHead) * 2)])
            }
            tail.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            prevCont.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            if hasStems {
                vocTail.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
                instTail.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            }
            let tailStart = startPos + hs
            let availTail = max(0, min(totalFrames - tailStart, hs))
            for k in 0..<availTail {
                let wf = win[hs + k]
                let sIdx = (tailStart + k) * 2
                let dIdx = k * 2
                for c in 0..<2 {
                    let sv = fullSrc[sIdx + c]
                    prevCont[dIdx + c] = sv
                    tail[dIdx + c] = sv * wf
                    if hasStems, let vocSrc, let instSrc {
                        vocTail[dIdx + c] = vocSrc[sIdx + c] * wf
                        instTail[dIdx + c] = instSrc[sIdx + c] * wf
                    }
                }
            }
            anaPos = Double(startPos) + Double(hs) * Double(rate)
            outPos = 0
            outAvail = availHead
            initialized = true
            return true
        }

        let nom = Int(round(anaPos))
        guard totalFrames > 0, nom < totalFrames else { return false }
        let sMinBase = max(0, nom - search)
        let maxValidStart = max(0, totalFrames - w)
        let sMax = min(nom + search, maxValidStart)
        let sMin = min(sMinBase, sMax)
        let clampedNom = min(max(nom, sMin), sMax)
        let bestPos = findBestLag(sMin: sMin, sMax: sMax, nom: clampedNom)

        for k in 0..<hs {
            let wRise = win[k]
            let wFall = win[hs + k]
            let headFrame = min(totalFrames - 1, bestPos + k)
            let tailFrame = min(totalFrames - 1, bestPos + hs + k)
            let hIdx = headFrame * 2
            let tIdx = tailFrame * 2
            let dIdx = k * 2
            for c in 0..<2 {
                outFull[dIdx + c] = tail[dIdx + c] + fullSrc[hIdx + c] * wRise
                let nextCont = fullSrc[tIdx + c]
                prevCont[dIdx + c] = nextCont
                tail[dIdx + c] = nextCont * wFall
                if hasStems, let vocSrc, let instSrc {
                    outVoc[dIdx + c] = vocTail[dIdx + c] + vocSrc[hIdx + c] * wRise
                    outInst[dIdx + c] = instTail[dIdx + c] + instSrc[hIdx + c] * wRise
                    vocTail[dIdx + c] = vocSrc[tIdx + c] * wFall
                    instTail[dIdx + c] = instSrc[tIdx + c] * wFall
                }
            }
        }

        anaPos += Double(hs) * Double(rate)
        outPos = 0
        outAvail = hs
        return true
    }

    private func findBestLag(sMin: Int, sMax: Int, nom: Int) -> Int {
        guard sMax > sMin else { return sMin }
        var refEnergy = 0.0
        for k in stride(from: 0, to: hs, by: 4) {
            let idx = k * 2
            let s0 = Double(prevCont[idx])
            let s1 = Double(prevCont[idx + 1])
            refEnergy += s0 * s0 + s1 * s1
        }
        guard refEnergy >= 1e-8 else { return nom }

        var bestPos = nom
        var bestScore = -2.0
        let invSpan = 1.0 / Double(max(1, search))

        for cand in stride(from: sMin, through: sMax, by: 4) {
            var dot = 0.0
            var candEnergy = 0.0
            for k in stride(from: 0, to: hs, by: 4) {
                let rIdx = k * 2
                let cIdx = (cand + k) * 2
                let r0 = Double(prevCont[rIdx])
                let c0 = Double(fullSrc[cIdx])
                let r1 = Double(prevCont[rIdx + 1])
                let c1 = Double(fullSrc[cIdx + 1])
                dot += r0 * c0 + r1 * c1
                candEnergy += c0 * c0 + c1 * c1
            }
            let corr = candEnergy > 1e-10 ? dot / sqrt(refEnergy * candEnergy) : 0.0
            let score = corr - 0.015 * Double(abs(cand - nom)) * invSpan
            if score > bestScore {
                bestScore = score
                bestPos = cand
            }
        }

        let fMin = max(sMin, bestPos - 4)
        let fMax = min(sMax, bestPos + 4)
        for cand in fMin...fMax {
            var dot = 0.0
            var candEnergy = 0.0
            for k in stride(from: 0, to: hs, by: 2) {
                let rIdx = k * 2
                let cIdx = (cand + k) * 2
                let r0 = Double(prevCont[rIdx])
                let c0 = Double(fullSrc[cIdx])
                let r1 = Double(prevCont[rIdx + 1])
                let c1 = Double(fullSrc[cIdx + 1])
                dot += r0 * c0 + r1 * c1
                candEnergy += c0 * c0 + c1 * c1
            }
            let corr = candEnergy > 1e-10 ? dot / sqrt(refEnergy * candEnergy) : 0.0
            let score = corr - 0.015 * Double(abs(cand - nom)) * invSpan
            if score > bestScore {
                bestScore = score
                bestPos = cand
            }
        }
        return bestPos
    }

    public static func cubicHermite(_ xm1: Float, _ x0: Float, _ x1: Float, _ x2: Float, _ t: Float) -> Float {
        let c0 = x0
        let c1 = 0.5 * (x1 - xm1)
        let c2 = xm1 - 2.5 * x0 + 2.0 * x1 - 0.5 * x2
        let c3 = 0.5 * (x2 - xm1) + 1.5 * (x0 - x1)
        return ((c3 * t + c2) * t + c1) * t + c0
    }
}
