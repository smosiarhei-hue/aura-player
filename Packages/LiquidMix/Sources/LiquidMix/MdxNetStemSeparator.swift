import Foundation

/// Exact Mixed-Radix Cooley-Tukey 7680-point (15 x 512) FFT and centered reflect-padded STFT/iSTFT
/// matching PyTorch/UVR5 MDX-Net (n_fft=7680, hop_length=1024, dim_f=3072, dim_t=256, periodic Hann window).
final class MixedRadixFft7680 {
    static let n = 7680
    static let radixM = 15
    static let radixK = 512
    static let halfBins = n / 2 + 1       // 3841
    static let dimF = 3072
    static let dimT = 256
    static let hop = 1024
    static let chunkSamples = hop * (dimT - 1)       // 261120
    static let trim = n / 2                          // 3840
    static let genSize = chunkSamples - 2 * trim     // 253440
    static let paddedChunkSamples = chunkSamples + n // 268800

    private static let hannWindow: [Float] = LiquidMixFeatures.periodicHann(n)
    private static let winSqNorm: [Float] = buildWinSqNorm()
    private static let twiddleRe: [Double] = buildTwiddle(cosPart: true)
    private static let twiddleIm: [Double] = buildTwiddle(cosPart: false)
    private static let dft15Re: [Double] = buildDft15(cosPart: true)
    private static let dft15Im: [Double] = buildDft15(cosPart: false)
    private static let bitRev512: [Int] = buildBitRev(radixK)
    private static let stageCos512: [Double] = buildStageTwiddle(radixK, cosPart: true)
    private static let stageSin512: [Double] = buildStageTwiddle(radixK, cosPart: false)

    private var sliceRe = [Double](repeating: 0, count: radixK)
    private var sliceIm = [Double](repeating: 0, count: radixK)
    private var workRe = [Double](repeating: 0, count: n)
    private var workIm = [Double](repeating: 0, count: n)
    private var fullRe = [Float](repeating: 0, count: n)
    private var fullIm = [Float](repeating: 0, count: n)
    private var padL = [Float](repeating: 0, count: paddedChunkSamples)
    private var padR = [Float](repeating: 0, count: paddedChunkSamples)
    private var frameIn = [Float](repeating: 0, count: n)
    private var specRe = [Float](repeating: 0, count: dimF)
    private var specIm = [Float](repeating: 0, count: dimF)
    private var frameOut = [Float](repeating: 0, count: n)
    private var accum = [Float](repeating: 0, count: paddedChunkSamples)

    func forward(_ realInput7680: [Float], outRe: inout [Float], outIm: inout [Float], binsToWrite: Int = dimF) {
        let count = min(max(0, binsToWrite), min(Self.halfBins, min(outRe.count, outIm.count)))
        guard count > 0 else { return }

        for n0 in 0..<Self.radixM {
            for n1 in 0..<Self.radixK {
                sliceRe[n1] = Double(realInput7680[n1 * Self.radixM + n0])
                sliceIm[n1] = 0.0
            }
            fft512(&sliceRe, &sliceIm)

            let rowOff = n0 * Self.radixK
            for k1 in 0..<Self.radixK {
                let idx = rowOff + k1
                let tr = Self.twiddleRe[idx]
                let ti = Self.twiddleIm[idx]
                let xr = sliceRe[k1]
                let xi = sliceIm[k1]
                workRe[idx] = xr * tr - xi * ti
                workIm[idx] = xr * ti + xi * tr
            }
        }

        let maxK0 = (count - 1) / Self.radixK
        for k0 in 0...maxK0 {
            let baseK = k0 * Self.radixK
            let dftOff = k0 * Self.radixM
            let k1End = min(Self.radixK, count - baseK)
            for k1 in 0..<k1End {
                var sumRe = 0.0
                var sumIm = 0.0
                for n0 in 0..<Self.radixM {
                    let dIdx = dftOff + n0
                    let wIdx = n0 * Self.radixK + k1
                    let wr = workRe[wIdx]
                    let wi = workIm[wIdx]
                    let cr = Self.dft15Re[dIdx]
                    let ci = Self.dft15Im[dIdx]
                    sumRe += wr * cr - wi * ci
                    sumIm += wr * ci + wi * cr
                }
                let outIdx = baseK + k1
                outRe[outIdx] = Float(sumRe)
                outIm[outIdx] = Float(sumIm)
            }
        }
    }

    func inverseReal(_ specReIn: [Float], _ specImIn: [Float], activeBins: Int, outReal7680: inout [Float]) {
        fullRe.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
        fullIm.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }

        let maxBins = min(max(0, activeBins), min(Self.halfBins, min(specReIn.count, specImIn.count)))
        if maxBins > 0 {
            fullRe[0] = specReIn[0]
            fullIm[0] = -specImIn[0]
            let symLimit = min(Self.n / 2, maxBins)
            for k in 1..<symLimit {
                let re = specReIn[k]
                let im = specImIn[k]
                fullRe[k] = re
                fullIm[k] = -im
                fullRe[Self.n - k] = re
                fullIm[Self.n - k] = im
            }
            if maxBins > Self.n / 2 {
                fullRe[Self.n / 2] = specReIn[Self.n / 2]
                fullIm[Self.n / 2] = 0
            }
        }

        for n0 in 0..<Self.radixM {
            for n1 in 0..<Self.radixK {
                let idx = n1 * Self.radixM + n0
                sliceRe[n1] = Double(fullRe[idx])
                sliceIm[n1] = Double(fullIm[idx])
            }
            fft512(&sliceRe, &sliceIm)

            let rowOff = n0 * Self.radixK
            for k1 in 0..<Self.radixK {
                let idx = rowOff + k1
                let tr = Self.twiddleRe[idx]
                let ti = Self.twiddleIm[idx]
                let xr = sliceRe[k1]
                let xi = sliceIm[k1]
                workRe[idx] = xr * tr - xi * ti
                workIm[idx] = xr * ti + xi * tr
            }
        }

        let invN = 1.0 / Double(Self.n)
        for k0 in 0..<Self.radixM {
            let baseK = k0 * Self.radixK
            let dftOff = k0 * Self.radixM
            for k1 in 0..<Self.radixK {
                var sumRe = 0.0
                for n0 in 0..<Self.radixM {
                    let dIdx = dftOff + n0
                    let wIdx = n0 * Self.radixK + k1
                    sumRe += workRe[wIdx] * Self.dft15Re[dIdx] - workIm[wIdx] * Self.dft15Im[dIdx]
                }
                outReal7680[baseK + k1] = Float(sumRe * invN)
            }
        }
    }

    func computeStftChunk(leftChunk: ArraySlice<Float>, rightChunk: ArraySlice<Float>, tensor: inout [Float]) {
        precondition(leftChunk.count == Self.chunkSamples && rightChunk.count == Self.chunkSamples)
        reflectPadChunk(leftChunk, into: &padL)
        reflectPadChunk(rightChunk, into: &padR)

        for ch in 0..<2 {
            let src = ch == 0 ? padL : padR
            let chReBase = (ch * 2) * Self.dimF * Self.dimT
            let chImBase = (ch * 2 + 1) * Self.dimF * Self.dimT
            for f in 0..<Self.dimT {
                let start = f * Self.hop
                for i in 0..<Self.n {
                    frameIn[i] = src[start + i] * Self.hannWindow[i]
                }
                forward(frameIn, outRe: &specRe, outIm: &specIm, binsToWrite: Self.dimF)
                for b in 0..<Self.dimF {
                    let pos = b * Self.dimT + f
                    tensor[chReBase + pos] = specRe[b]
                    tensor[chImBase + pos] = specIm[b]
                }
            }
        }
    }

    func computeIstftChunk(
        outTensor: [Float],
        outLeftChunk: inout [Float],
        outRightChunk: inout [Float],
        subBassZeroMaxBin: Int = 12
    ) {
        for ch in 0..<2 {
            accum.withUnsafeMutableBufferPointer { $0.initialize(repeating: 0) }
            let chReBase = (ch * 2) * Self.dimF * Self.dimT
            let chImBase = (ch * 2 + 1) * Self.dimF * Self.dimT
            for f in 0..<Self.dimT {
                for b in 0..<Self.dimF {
                    if b <= subBassZeroMaxBin {
                        specRe[b] = 0
                        specIm[b] = 0
                    } else {
                        let pos = b * Self.dimT + f
                        specRe[b] = outTensor[chReBase + pos]
                        specIm[b] = outTensor[chImBase + pos]
                    }
                }
                inverseReal(specRe, specIm, activeBins: Self.dimF, outReal7680: &frameOut)
                let start = f * Self.hop
                for i in 0..<Self.n {
                    accum[start + i] += frameOut[i] * Self.hannWindow[i]
                }
            }
            for i in 0..<Self.chunkSamples {
                let norm = Self.winSqNorm[Self.trim + i]
                let v = norm > 1e-6 ? accum[Self.trim + i] / norm : 0
                let clamped = v.isFinite ? min(max(v, -1.5), 1.5) : 0
                if ch == 0 {
                    outLeftChunk[i] = clamped
                } else {
                    outRightChunk[i] = clamped
                }
            }
        }
    }

    private func reflectPadChunk(_ src: ArraySlice<Float>, into dst: inout [Float]) {
        let base = src.startIndex
        for i in 0..<Self.trim {
            dst[i] = src[base + Self.trim - i]
        }
        for i in 0..<Self.chunkSamples {
            dst[Self.trim + i] = src[base + i]
        }
        for i in 0..<Self.trim {
            dst[Self.trim + Self.chunkSamples + i] = src[base + Self.chunkSamples - 2 - i]
        }
    }

    private func fft512(_ re: inout [Double], _ im: inout [Double]) {
        for i in 0..<Self.radixK {
            let j = Self.bitRev512[i]
            if i < j {
                re.swapAt(i, j)
                im.swapAt(i, j)
            }
        }

        var twIdx = 0
        var half = 1
        while half < Self.radixK {
            let step = half << 1
            var k = 0
            while k < Self.radixK {
                for j in 0..<half {
                    let wr = Self.stageCos512[twIdx + j]
                    let wi = Self.stageSin512[twIdx + j]
                    let i0 = k + j
                    let i1 = i0 + half
                    let tr = re[i1] * wr - im[i1] * wi
                    let ti = re[i1] * wi + im[i1] * wr
                    re[i1] = re[i0] - tr
                    im[i1] = im[i0] - ti
                    re[i0] += tr
                    im[i0] += ti
                }
                k += step
            }
            twIdx += half
            half = step
        }
    }

    private static func buildWinSqNorm() -> [Float] {
        var sq = [Float](repeating: 0, count: paddedChunkSamples)
        for f in 0..<dimT {
            let start = f * hop
            for i in 0..<n {
                let w = hannWindow[i]
                sq[start + i] += w * w
            }
        }
        return sq
    }

    private static func buildTwiddle(cosPart: Bool) -> [Double] {
        var tbl = [Double](repeating: 0, count: n)
        for n0 in 0..<radixM {
            let row = n0 * radixK
            for k1 in 0..<radixK {
                let angle = -2.0 * .pi * Double(k1 * n0) / Double(n)
                tbl[row + k1] = cosPart ? cos(angle) : sin(angle)
            }
        }
        return tbl
    }

    private static func buildDft15(cosPart: Bool) -> [Double] {
        var tbl = [Double](repeating: 0, count: radixM * radixM)
        for k0 in 0..<radixM {
            for n0 in 0..<radixM {
                let angle = -2.0 * .pi * Double(k0 * n0) / Double(radixM)
                tbl[k0 * radixM + n0] = cosPart ? cos(angle) : sin(angle)
            }
        }
        return tbl
    }

    private static func buildBitRev(_ n: Int) -> [Int] {
        let bits = Int(round(log2(Double(n))))
        var perm = [Int](repeating: 0, count: n)
        for i in 0..<n {
            var x = i
            var r = 0
            for _ in 0..<bits {
                r = (r << 1) | (x & 1)
                x >>= 1
            }
            perm[i] = r
        }
        return perm
    }

    private static func buildStageTwiddle(_ n: Int, cosPart: Bool) -> [Double] {
        var list: [Double] = []
        list.reserveCapacity(n)
        var half = 1
        while half < n {
            let step = half << 1
            for j in 0..<half {
                let angle = -2.0 * .pi * Double(j) / Double(step)
                list.append(cosPart ? cos(angle) : sin(angle))
            }
            half = step
        }
        return list
    }
}

/// UVR MDX-Net stereo vocal/instrumental stem separator backed by `Kim_Vocal_2.onnx`.
public actor MdxNetStemSeparator {
    public static let shared = MdxNetStemSeparator()
    public static let compensate: Float = 1.009
    private static let modelSampleRate = 44100
    private static let maxWindowSeconds = 44.0

    private var session: LiquidMixOrtSession?
    private var loadedPath: String?

    public init() {}

    public func unloadSession() async {
        if let session {
            await session.close()
        }
        session = nil
        loadedPath = nil
    }

    public func separateVocalAndInstrumentalStems(
        interleaved: [Float],
        channels: Int,
        sourceSampleRate: Int,
        targetSampleRate: Int,
        explicitModelURL: URL? = nil
    ) async -> LiquidMixNeuralStems? {
        guard interleaved.count >= max(1, channels) * max(8000, sourceSampleRate) * 2 else {
            return nil
        }

        let modelURL: URL?
        if let explicitModelURL {
            modelURL = explicitModelURL
        } else {
            modelURL = await LiquidMixModelStore.shared.localURL(for: .kimVocal2)?.url
        }
        guard let modelURL else { return nil }

        var (left44, right44) = LiquidMixResampler.resampleStereoPlanar(
            interleaved: interleaved,
            channels: channels,
            from: sourceSampleRate,
            to: Self.modelSampleRate
        )
        guard left44.count >= MixedRadixFft7680.n, right44.count >= MixedRadixFft7680.n else {
            return nil
        }

        let maxSamples44 = min(
            min(left44.count, right44.count),
            Int(round(Self.maxWindowSeconds * Double(Self.modelSampleRate)))
        )
        if left44.count > maxSamples44 { left44 = Array(left44.prefix(maxSamples44)) }
        if right44.count > maxSamples44 { right44 = Array(right44.prefix(maxSamples44)) }

        guard let ort = getOrCreateSession(modelURL: modelURL) else {
            return nil
        }

        let trim = MixedRadixFft7680.trim
        let genSize = MixedRadixFft7680.genSize
        let chunkSamples = MixedRadixFft7680.chunkSamples
        let padTail = (genSize - (maxSamples44 % genSize)) % genSize
        let totalPaddedLen = trim + maxSamples44 + padTail + trim

        var paddedL = [Float](repeating: 0, count: totalPaddedLen)
        var paddedR = [Float](repeating: 0, count: totalPaddedLen)
        for i in 0..<trim where trim - i < maxSamples44 {
            paddedL[i] = left44[trim - i]
            paddedR[i] = right44[trim - i]
        }
        paddedL.replaceSubrange(trim..<(trim + maxSamples44), with: left44)
        paddedR.replaceSubrange(trim..<(trim + maxSamples44), with: right44)
        for i in 0..<trim where maxSamples44 >= 2 + i {
            paddedL[trim + maxSamples44 + i] = left44[maxSamples44 - 2 - i]
            paddedR[trim + maxSamples44 + i] = right44[maxSamples44 - 2 - i]
        }

        var vocLeft44 = [Float](repeating: 0, count: maxSamples44)
        var vocRight44 = [Float](repeating: 0, count: maxSamples44)
        let fft = MixedRadixFft7680()
        var inTensor = [Float](repeating: 0, count: 4 * MixedRadixFft7680.dimF * MixedRadixFft7680.dimT)
        var outChunkL = [Float](repeating: 0, count: chunkSamples)
        var outChunkR = [Float](repeating: 0, count: chunkSamples)
        let dims: [Int64] = [1, 4, Int64(MixedRadixFft7680.dimF), Int64(MixedRadixFft7680.dimT)]

        var pos = 0
        while pos < maxSamples44 {
            if Task.isCancelled { return nil }
            fft.computeStftChunk(
                leftChunk: paddedL[pos..<(pos + chunkSamples)],
                rightChunk: paddedR[pos..<(pos + chunkSamples)],
                tensor: &inTensor
            )

            let input = LiquidMixTensorInput(name: "input", data: inTensor, dims: dims)
            guard let outputs = try? await ort.run(inputs: [input], outputNames: ["output"]),
                  let outArr = outputs.first?.data,
                  outArr.count >= inTensor.count else {
                return nil
            }

            fft.computeIstftChunk(
                outTensor: outArr,
                outLeftChunk: &outChunkL,
                outRightChunk: &outChunkR,
                subBassZeroMaxBin: 12
            )

            let copyLen = min(genSize, maxSamples44 - pos)
            for i in 0..<copyLen {
                vocLeft44[pos + i] = min(max(outChunkL[trim + i] * Self.compensate, -1.5), 1.5)
                vocRight44[pos + i] = min(max(outChunkR[trim + i] * Self.compensate, -1.5), 1.5)
            }
            pos += genSize
            await Task.yield()
        }

        let origInterleaved44 = interleaveStereo(left: left44, right: right44)
        let vocInterleaved44 = interleaveStereo(left: vocLeft44, right: vocRight44)
        var origOut = targetSampleRate == Self.modelSampleRate
            ? origInterleaved44
            : LiquidMixResampler.resampleStereoInterleaved(origInterleaved44, from: Self.modelSampleRate, to: targetSampleRate)
        var vocOut = targetSampleRate == Self.modelSampleRate
            ? vocInterleaved44
            : LiquidMixResampler.resampleStereoInterleaved(vocInterleaved44, from: Self.modelSampleRate, to: targetSampleRate)

        let frames = min(origOut.count, vocOut.count) / 2
        let sampleCount = frames * 2
        if origOut.count > sampleCount { origOut.removeLast(origOut.count - sampleCount) }
        if vocOut.count > sampleCount { vocOut.removeLast(vocOut.count - sampleCount) }

        var instOut = [Float](repeating: 0, count: sampleCount)
        for i in 0..<sampleCount {
            let v = vocOut[i].isFinite ? vocOut[i] : 0
            let o = origOut[i].isFinite ? origOut[i] : 0
            vocOut[i] = v
            instOut[i] = o - v
        }

        return LiquidMixNeuralStems(
            sampleRate: targetSampleRate,
            vocalStereo: vocOut,
            instrumentalStereo: instOut
        )
    }

    private func getOrCreateSession(modelURL: URL) -> LiquidMixOrtSession? {
        if let session, loadedPath == modelURL.path {
            return session
        }
        session = nil
        loadedPath = nil

        let threads = min(2, max(1, ProcessInfo.processInfo.activeProcessorCount / 4))
        // Try CoreML EP + ORT_ENABLE_ALL first, gracefully falling back to basic CPU EP in C bridge.
        if let created = try? LiquidMixOrtSession(
            modelURL: modelURL,
            intraOpThreads: threads,
            optimization: .all,
            enableCoreML: true
        ) {
            self.session = created
            self.loadedPath = modelURL.path
            return created
        }
        if let createdBasic = try? LiquidMixOrtSession(
            modelURL: modelURL,
            intraOpThreads: threads,
            optimization: .basic,
            enableCoreML: false
        ) {
            self.session = createdBasic
            self.loadedPath = modelURL.path
            return createdBasic
        }
        return nil
    }

    private func interleaveStereo(left: [Float], right: [Float]) -> [Float] {
        let frames = min(left.count, right.count)
        var out = [Float](repeating: 0, count: frames * 2)
        for f in 0..<frames {
            out[f * 2] = left[f]
            out[f * 2 + 1] = right[f]
        }
        return out
    }
}
