import Accelerate
import Foundation

// MARK: - Resampling Utilities

public enum LiquidMixResampler {
    /// Resamples mono Float32 samples using linear-phase windowed-sinc interpolation (or fast linear fallback for tiny inputs).
    public static func resampleMono(_ samples: [Float], from sourceRate: Int, to targetRate: Int) -> [Float] {
        guard !samples.isEmpty, sourceRate > 0, targetRate > 0 else { return [] }
        if sourceRate == targetRate { return samples }

        let ratio = Double(sourceRate) / Double(targetRate)
        let outCount = max(1, Int(ceil(Double(samples.count) * Double(targetRate) / Double(sourceRate))))
        var out = [Float](repeating: 0, count: outCount)

        // Precompute cutoff to prevent aliasing when downsampling
        let cutoff = min(1.0, Double(targetRate) / Double(sourceRate))
        let halfWidth = 8 // 16-tap Blackman-windowed sinc

        samples.withUnsafeBufferPointer { src in
            for i in 0..<outCount {
                let center = Double(i) * ratio
                let centerIdx = Int(floor(center))
                let lo = centerIdx - halfWidth + 1
                let hi = centerIdx + halfWidth
                var acc = 0.0
                var weightSum = 0.0
                for j in lo...hi {
                    guard j >= 0 && j < src.count else { continue }
                    let dx = center - Double(j)
                    let u = dx * cutoff
                    let sinc = abs(u) < 1e-8 ? cutoff : (sin(.pi * u) / (.pi * dx))
                    let normPos = (dx / Double(halfWidth) + 1.0) * 0.5
                    let win: Double
                    if normPos <= 0.0 || normPos >= 1.0 {
                        win = 0.0
                    } else {
                        win = 0.42 - 0.5 * cos(2.0 * .pi * normPos) + 0.08 * cos(4.0 * .pi * normPos)
                    }
                    let w = sinc * win
                    acc += Double(src[j]) * w
                    weightSum += w
                }
                out[i] = weightSum > 1e-9 ? Float(acc / weightSum) : (centerIdx >= 0 && centerIdx < src.count ? src[centerIdx] : 0)
            }
        }
        return out
    }

    public static func resampleStereoPlanar(
        interleaved: [Float],
        channels: Int,
        from sourceRate: Int,
        to targetRate: Int
    ) -> (left: [Float], right: [Float]) {
        guard !interleaved.isEmpty, channels > 0, sourceRate > 0, targetRate > 0 else {
            return ([], [])
        }
        let frames = interleaved.count / channels
        guard frames > 0 else { return ([], []) }

        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        if channels >= 2 {
            for f in 0..<frames {
                left[f] = interleaved[f * channels]
                right[f] = interleaved[f * channels + 1]
            }
        } else {
            for f in 0..<frames {
                let s = interleaved[f]
                left[f] = s
                right[f] = s
            }
        }

        if sourceRate == targetRate {
            return (left, right)
        }
        return (
            resampleMono(left, from: sourceRate, to: targetRate),
            resampleMono(right, from: sourceRate, to: targetRate)
        )
    }

    public static func resampleStereoInterleaved(
        _ interleaved: [Float],
        from sourceRate: Int,
        to targetRate: Int
    ) -> [Float] {
        guard sourceRate != targetRate, !interleaved.isEmpty else { return interleaved }
        let (l, r) = resampleStereoPlanar(interleaved: interleaved, channels: 2, from: sourceRate, to: targetRate)
        let n = min(l.count, r.count)
        var out = [Float](repeating: 0, count: n * 2)
        for i in 0..<n {
            out[i * 2] = l[i]
            out[i * 2 + 1] = r[i]
        }
        return out
    }

    public static func stereoToMono(_ interleaved: [Float], channels: Int) -> [Float] {
        guard channels > 0 else { return [] }
        if channels == 1 { return interleaved }
        let frames = interleaved.count / channels
        var mono = [Float](repeating: 0, count: frames)
        if channels == 2 {
            for f in 0..<frames {
                mono[f] = 0.5 * (interleaved[f * 2] + interleaved[f * 2 + 1])
            }
        } else {
            let scale = 1.0 / Float(channels)
            for f in 0..<frames {
                var sum: Float = 0
                let base = f * channels
                for c in 0..<channels {
                    sum += interleaved[base + c]
                }
                mono[f] = sum * scale
            }
        }
        return mono
    }
}

// MARK: - Accelerate Real FFT Helper (1:1 DFT scaling with NWaves.RealFft / numpy.fft.rfft)

final class AccelerateRealFFT {
    let n: Int
    let halfN: Int
    let log2N: vDSP_Length
    private let setup: FFTSetup
    private var realBuf: [Float]
    private var imagBuf: [Float]

    init(size: Int) {
        self.n = size
        self.halfN = size / 2
        self.log2N = vDSP_Length(round(log2(Double(size))))
        self.setup = vDSP_create_fftsetup(self.log2N, FFTRadix(kFFTRadix2))!
        self.realBuf = [Float](repeating: 0, count: self.halfN)
        self.imagBuf = [Float](repeating: 0, count: self.halfN)
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
    }

    /// Computes unscaled real-to-half-complex power spectrum |X[k]|^2 for k = 0...(N/2).
    func powerSpectrum(_ frame: [Float], outPower: inout [Float]) {
        realBuf.withUnsafeMutableBufferPointer { rPtr in
            imagBuf.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                frame.withUnsafeBytes { rawBytes in
                    let complexPtr = rawBytes.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(complexPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(setup, &split, 1, log2N, FFTDirection(kFFTDirection_Forward))

                // Undo vDSP 2x scaling on real forward transform
                let dc = rPtr[0] * 0.5
                let nyq = iPtr[0] * 0.5
                outPower[0] = dc * dc
                for k in 1..<halfN {
                    let re = rPtr[k] * 0.5
                    let im = iPtr[k] * 0.5
                    outPower[k] = re * re + im * im
                }
                outPower[halfN] = nyq * nyq
            }
        }
    }

    /// Computes normalized magnitude spectrum |X[k]| / sqrt(N) for k = 0...(N/2).
    func normalizedMagnitudeSpectrum(_ frame: [Float], normDivisor: Float, outMag: inout [Float]) {
        realBuf.withUnsafeMutableBufferPointer { rPtr in
            imagBuf.withUnsafeMutableBufferPointer { iPtr in
                var split = DSPSplitComplex(realp: rPtr.baseAddress!, imagp: iPtr.baseAddress!)
                frame.withUnsafeBytes { rawBytes in
                    let complexPtr = rawBytes.bindMemory(to: DSPComplex.self)
                    vDSP_ctoz(complexPtr.baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                }
                vDSP_fft_zrip(setup, &split, 1, log2N, FFTDirection(kFFTDirection_Forward))

                let scale = 0.5 / normDivisor
                outMag[0] = abs(rPtr[0] * scale)
                for k in 1..<halfN {
                    let re = rPtr[k] * scale
                    let im = iPtr[k] * scale
                    outMag[k] = sqrt(re * re + im * im)
                }
                outMag[halfN] = abs(iPtr[0] * scale)
            }
        }
    }
}

// MARK: - LiquidMixNet v3 & Beat This! Spectrogram Front Ends

public enum LiquidMixFeatures {
    public static let sampleRate = 22050
    public static let hop = 441
    public static let melFft = 1024
    public static let chromaFft = 8192
    public static let mels = 128
    public static let featDim = 140

    private struct FilterBand {
        let first: Int
        let weights: [Float]
    }

    private static let melWindow: [Float] = periodicHann(melFft)
    private static let chromaWindow: [Float] = periodicHann(chromaFft)
    private static let melBank: [FilterBand] = buildMelBank()
    private static let chromaBank: [FilterBand] = buildChromaBank()
    private static let beatMelBank: [FilterBand] = buildBeatThisMelBank()

    /// Exact port of AutoMixLiquidMix.cs LiquidMixFeatures.Compute (128 Slaney log-mel + 12 log-MIDI chroma @ 50 FPS).
    public static func compute(mono22050: [Float]) -> (features: [Float], frames: Int) {
        guard mono22050.count >= sampleRate * 4 else { return ([], 0) }

        var y = mono22050
        var peak: Float = 0
        vDSP_maxmgv(y, 1, &peak, vDSP_Length(y.count))
        if peak > 1e-6 {
            var gain = Float(0.95) / peak
            vDSP_vsmul(y, 1, &gain, &y, 1, vDSP_Length(y.count))
        }

        let frames = y.count / hop + 1
        var mel = [Float](repeating: 0, count: frames * mels)
        var chroma = [Float](repeating: 0, count: frames * 12)

        // 1. Slaney 128-bin Mel (n_fft = 1024)
        let fftM = AccelerateRealFFT(size: melFft)
        var bufM = [Float](repeating: 0, count: melFft)
        var pwrM = [Float](repeating: 0, count: melFft / 2 + 1)
        let padM = reflectPad(y, pad: melFft / 2)
        var sum = 0.0
        var sumSq = 0.0

        for f in 0..<frames {
            let start = f * hop
            for i in 0..<melFft {
                bufM[i] = padM[start + i] * melWindow[i]
            }
            fftM.powerSpectrum(bufM, outPower: &pwrM)
            for m in 0..<mels {
                let band = melBank[m]
                var e = 0.0
                for k in 0..<band.weights.count {
                    e += Double(pwrM[band.first + k] * band.weights[k])
                }
                let v = Float(log(1.0 + 10.0 * e))
                mel[f * mels + m] = v
                sum += Double(v)
                sumSq += Double(v) * Double(v)
            }
        }

        let totalN = Double(frames * mels)
        let mean = sum / totalN
        let std = sqrt(max(0.0, sumSq / totalN - mean * mean)) + 1e-5

        // 2. Log-MIDI 12-bin Chroma (n_fft = 8192)
        let fftC = AccelerateRealFFT(size: chromaFft)
        var bufC = [Float](repeating: 0, count: chromaFft)
        var pwrC = [Float](repeating: 0, count: chromaFft / 2 + 1)
        let padC = reflectPad(y, pad: chromaFft / 2)
        var cv = [Double](repeating: 0, count: 12)

        for f in 0..<frames {
            let start = f * hop
            for i in 0..<chromaFft {
                bufC[i] = padC[start + i] * chromaWindow[i]
            }
            fftC.powerSpectrum(bufC, outPower: &pwrC)
            var mx = 0.0
            for c in 0..<12 {
                let band = chromaBank[c]
                var e = 0.0
                for k in 0..<band.weights.count {
                    e += Double(pwrC[band.first + k] * band.weights[k])
                }
                cv[c] = log(1.0 + 100.0 * e)
                if cv[c] > mx { mx = cv[c] }
            }
            let denom = mx + 1e-6
            for c in 0..<12 {
                chroma[f * 12 + c] = Float(cv[c] / denom)
            }
        }

        var feats = [Float](repeating: 0, count: frames * featDim)
        for f in 0..<frames {
            let dstBase = f * featDim
            let melBase = f * mels
            let chrBase = f * 12
            for m in 0..<mels {
                feats[dstBase + m] = Float((Double(mel[melBase + m]) - mean) / std)
            }
            for c in 0..<12 {
                feats[dstBase + mels + c] = chroma[chrBase + c]
            }
        }
        return (feats, frames)
    }

    /// Exact port of Beat This! 128-band Slaney log-mel spectrogram matching torch.stft(center=True, reflect, normalized=True).
    public static func computeBeatThisMel(mono22050: [Float]) -> (values: [Float], frames: Int) {
        let pad = melFft / 2
        guard mono22050.count > pad + 1 else { return ([], 0) }
        let padded = reflectPad(mono22050, pad: pad)
        guard padded.count >= melFft else { return ([], 0) }

        let frames = (padded.count - melFft) / hop + 1
        var values = [Float](repeating: 0, count: frames * mels)
        let fft = AccelerateRealFFT(size: melFft)
        var frameBuf = [Float](repeating: 0, count: melFft)
        var mag = [Float](repeating: 0, count: melFft / 2 + 1)
        let normDivisor = sqrtf(Float(melFft))

        for f in 0..<frames {
            let start = f * hop
            for i in 0..<melFft {
                frameBuf[i] = padded[start + i] * melWindow[i]
            }
            fft.normalizedMagnitudeSpectrum(frameBuf, normDivisor: normDivisor, outMag: &mag)
            let rowOffset = f * mels
            for m in 0..<mels {
                let band = beatMelBank[m]
                var energy = 0.0
                for k in 0..<band.weights.count {
                    energy += Double(mag[band.first + k] * band.weights[k])
                }
                values[rowOffset + m] = logf(1.0 + Float(1000.0 * max(energy, 1e-10)))
            }
        }
        return (values, frames)
    }

    public static func periodicHann(_ n: Int) -> [Float] {
        (0..<n).map { i in
            Float(0.5 - 0.5 * cos(2.0 * .pi * Double(i) / Double(n)))
        }
    }

    public static func reflectPad(_ src: [Float], pad: Int) -> [Float] {
        var dst = [Float](repeating: 0, count: src.count + 2 * pad)
        for i in 0..<pad {
            dst[i] = src[min(src.count - 1, pad - i)]
        }
        dst.replaceSubrange(pad..<(pad + src.count), with: src)
        for i in 0..<pad {
            dst[pad + src.count + i] = src[max(0, src.count - 2 - i)]
        }
        return dst
    }

    private static func hzToMel(_ hz: Double) -> Double {
        let fSp = 200.0 / 3.0
        let minLogHz = 1000.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0
        return hz >= minLogHz ? minLogMel + log(hz / minLogHz) / logStep : hz / fSp
    }

    private static func melToHz(_ mel: Double) -> Double {
        let fSp = 200.0 / 3.0
        let minLogHz = 1000.0
        let minLogMel = minLogHz / fSp
        let logStep = log(6.4) / 27.0
        return mel >= minLogMel ? minLogHz * exp(logStep * (mel - minLogMel)) : fSp * mel
    }

    private static func buildMelBank() -> [FilterBand] {
        let fmin = 27.5
        let fmax = 11025.0
        let m0 = hzToMel(fmin)
        let m1 = hzToMel(fmax)
        let pts = (0..<(mels + 2)).map { i in
            melToHz(m0 + (m1 - m0) * Double(i) / Double(mels + 1))
        }
        let bins = melFft / 2 + 1
        var res: [FilterBand] = []
        res.reserveCapacity(mels)
        for m in 0..<mels {
            let lo = pts[m]
            let ce = pts[m + 1]
            let hi = pts[m + 2]
            let enorm = 2.0 / (hi - lo)
            var first = -1
            var last = -1
            var w = [Double](repeating: 0, count: bins)
            for b in 0..<bins {
                let hz = Double(b) * Double(sampleRate) / Double(melFft)
                let lower = (hz - lo) / (ce - lo)
                let upper = (hi - hz) / (hi - ce)
                let v = max(0.0, min(lower, upper)) * enorm
                w[b] = v
                if v > 0 {
                    if first < 0 { first = b }
                    last = b
                }
            }
            if first < 0 {
                res.append(FilterBand(first: 0, weights: [0]))
            } else {
                res.append(FilterBand(first: first, weights: (first...last).map { Float(w[$0]) }))
            }
        }
        return res
    }

    private static func buildBeatThisMelBank() -> [FilterBand] {
        let bins = melFft / 2 + 1
        let melMin = hzToMel(30.0)
        let melMax = hzToMel(11000.0)
        let edges = (0..<(mels + 2)).map { i in
            melToHz(melMin + (melMax - melMin) * Double(i) / Double(mels + 1))
        }
        var filters: [FilterBand] = []
        filters.reserveCapacity(mels)
        for m in 0..<mels {
            let left = edges[m]
            let centre = edges[m + 1]
            let right = edges[m + 2]
            let first = max(0, Int(floor(left * Double(melFft) / Double(sampleRate))))
            let last = min(bins - 1, Int(ceil(right * Double(melFft) / Double(sampleRate))))
            if last < first {
                filters.append(FilterBand(first: 0, weights: []))
                continue
            }
            var weights: [Float] = []
            weights.reserveCapacity(last - first + 1)
            for bin in first...last {
                let hz = Double(bin) * Double(sampleRate) / Double(melFft)
                let rising = centre > left ? (hz - left) / (centre - left) : 0.0
                let falling = right > centre ? (right - hz) / (right - centre) : 0.0
                weights.append(Float(max(0.0, min(rising, falling))))
            }
            filters.append(FilterBand(first: first, weights: weights))
        }
        return filters
    }

    private static func buildChromaBank() -> [FilterBand] {
        let bins = chromaFft / 2 + 1
        var rows = [[Double]](repeating: [Double](repeating: 0, count: bins), count: 12)
        for b in 0..<bins {
            let f = Double(b) * Double(sampleRate) / Double(chromaFft)
            if f < 45.0 || f > 3520.0 { continue }
            let midi = 69.0 + 12.0 * log2(max(f, 1.0) / 440.0)
            let octW = exp(-0.5 * pow((midi - 60.0) / 16.0, 2))
            let pc = ((midi.truncatingRemainder(dividingBy: 12.0)) + 12.0).truncatingRemainder(dividingBy: 12.0)
            for c in 0..<12 {
                let diff = abs(pc - Double(c))
                let d = min(diff, 12.0 - diff)
                rows[c][b] = exp(-0.5 * pow(d / 0.32, 2)) * octW
            }
        }
        var res: [FilterBand] = []
        res.reserveCapacity(12)
        for c in 0..<12 {
            let s = max(rows[c].reduce(0, +), 1e-6)
            var first = -1
            var last = -1
            for b in 0..<bins {
                rows[c][b] /= s
                if rows[c][b] > 1e-9 {
                    if first < 0 { first = b }
                    last = b
                }
            }
            if first < 0 {
                res.append(FilterBand(first: 0, weights: [0]))
            } else {
                res.append(FilterBand(first: first, weights: (first...last).map { Float(rows[c][$0]) }))
            }
        }
        return res
    }
}
