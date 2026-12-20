import Accelerate
import Foundation

public struct LiquidMixBeatGrid: Sendable {
    public let beats: [Double]
    public let downbeats: [Double]
    public let bpm: Double
    public let beatInterval: Double
    public let firstBeat: Double
    public let confidence: Double
}

public actor LiquidMixBeatTracker {
    public static let shared = LiquidMixBeatTracker()

    private static let beatChunkFrames = 1500
    private static let beatBorderFrames = 6
    private static let peakWindow = 7
    private static let minNeuralBeats = 8
    private static let minTempoBpm = 45.0
    private static let maxTempoBpm = 215.0

    private var beatSession: LiquidMixOrtSession?
    private var loadedPath: String?

    public init() {}

    public func unloadSession() async {
        let old = beatSession
        beatSession = nil
        loadedPath = nil
        if let old {
            await old.close()
        }
    }

    public func trackBeats(
        monoSamples: [Float],
        sampleRate: Int,
        offsetSeconds: Double = 0.0,
        explicitModelURL: URL? = nil
    ) async -> LiquidMixBeatGrid? {
        let modelURL: URL?
        if let explicitModelURL {
            modelURL = explicitModelURL
        } else {
            modelURL = await LiquidMixModelStore.shared.localURL(for: .beatThis)?.url
        }
        guard let modelURL else { return nil }

        let mono22 = LiquidMixResampler.resampleMono(
            monoSamples,
            from: sampleRate,
            to: LiquidMixFeatures.sampleRate
        )
        let (melValues, frames) = LiquidMixFeatures.computeBeatThisMel(mono22050: mono22)
        guard frames >= 120, !melValues.isEmpty else { return nil }

        guard let session = getOrCreateBeatSession(modelURL: modelURL) else {
            return nil
        }

        var beatLogits = [Float](repeating: 0, count: frames)
        var downbeatLogits = [Float](repeating: 0, count: frames)
        let stride = Self.beatChunkFrames - 2 * Self.beatBorderFrames
        var start = 0

        while start < frames {
            if Task.isCancelled { return nil }
            let len = min(Self.beatChunkFrames, frames - start)
            if len <= 2 * Self.beatBorderFrames && start > 0 { break }

            let chunkStart = start * LiquidMixFeatures.mels
            let chunkCount = len * LiquidMixFeatures.mels
            let chunk = Array(melValues[chunkStart..<(chunkStart + chunkCount)])
            let input = LiquidMixTensorInput(
                name: "input_spectrogram",
                data: chunk,
                dims: [1, Int64(len), Int64(LiquidMixFeatures.mels)]
            )

            guard let outputs = try? await session.run(inputs: [input], outputNames: ["beat", "downbeat"]),
                  outputs.count == 2,
                  outputs[0].data.count >= len,
                  outputs[1].data.count >= len else {
                return nil
            }

            let beatOut = outputs[0].data
            let downOut = outputs[1].data
            let keepFrom = start == 0 ? 0 : Self.beatBorderFrames
            let keepTo = start + len >= frames ? len : len - Self.beatBorderFrames
            for idx in keepFrom..<keepTo {
                let target = start + idx
                if target >= beatLogits.count { break }
                beatLogits[target] = beatOut[idx]
                downbeatLogits[target] = downOut[idx]
            }

            if start + len >= frames { break }
            start += stride
            await Task.yield()
        }

        let fps = Double(LiquidMixFeatures.sampleRate) / Double(LiquidMixFeatures.hop) // 50 Hz
        let beatFrames = Self.pickPeaksSubFrame(beatLogits)
        guard beatFrames.count >= Self.minNeuralBeats else { return nil }

        var beats: [Double] = []
        var beatPeakLogits: [Double] = []
        beats.reserveCapacity(beatFrames.count)
        beatPeakLogits.reserveCapacity(beatFrames.count)

        for bf in beatFrames {
            beats.append(offsetSeconds + bf / fps)
            let idx = min(max(Int(round(bf)), 0), beatLogits.count - 1)
            beatPeakLogits.append(Double(beatLogits[idx]))
        }

        let bpm = Self.tempoFromBeats(beats)
        guard bpm > 0 else { return nil }

        let rawDowns = Self.pickPeaksSubFrame(downbeatLogits)
        var snappedSet: Set<Double> = []
        for df in rawDowns {
            let dt = offsetSeconds + df / fps
            var nearest = beats[0]
            var bestDist = abs(dt - nearest)
            for b in beats.dropFirst() {
                let d = abs(dt - b)
                if d < bestDist {
                    bestDist = d
                    nearest = b
                }
            }
            snappedSet.insert(nearest)
        }
        let downbeats = snappedSet.isEmpty
            ? Self.inferDownbeatsFallback(beats)
            : snappedSet.sorted()

        let confidence = Self.computeBeatConfidence(beats: beats, peakLogits: beatPeakLogits)
        return LiquidMixBeatGrid(
            beats: beats,
            downbeats: downbeats,
            bpm: bpm,
            beatInterval: 60.0 / bpm,
            firstBeat: beats[0],
            confidence: confidence
        )
    }

    private func getOrCreateBeatSession(modelURL: URL) -> LiquidMixOrtSession? {
        if let beatSession, loadedPath == modelURL.path {
            return beatSession
        }
        beatSession = nil
        loadedPath = nil

        let threads = min(4, max(2, ProcessInfo.processInfo.activeProcessorCount / 2))
        for opt: LiquidMixOrtOptimization in [.all, .basic] {
            if let s = try? LiquidMixOrtSession(
                modelURL: modelURL,
                intraOpThreads: threads,
                optimization: opt,
                enableCoreML: false
            ) {
                self.beatSession = s
                self.loadedPath = modelURL.path
                return s
            }
        }
        return nil
    }

    // MARK: - Sub-Frame Peak Picking & DSP Fallbacks

    public static func pickPeaksSubFrame(_ logits: [Float]) -> [Double] {
        guard !logits.isEmpty else { return [] }
        let half = peakWindow / 2
        var peaks: [Int] = []
        peaks.reserveCapacity(logits.count / 16)

        for i in 0..<logits.count {
            if logits[i] <= 0 { continue }
            var isMax = true
            for d in -half...half {
                let n = i + d
                if n < 0 || n >= logits.count { continue }
                if logits[n] > logits[i] {
                    isMax = false
                    break
                }
            }
            if isMax { peaks.append(i) }
        }

        var deduped: [Int] = []
        var p = 0
        while p < peaks.count {
            var mean = Double(peaks[p])
            var count = 1
            while p + 1 < peaks.count && Double(peaks[p + 1]) - mean <= 1.0 {
                p += 1
                count += 1
                mean += (Double(peaks[p]) - mean) / Double(count)
            }
            deduped.append(Int(round(mean)))
            p += 1
        }

        return deduped.map { frame in
            guard frame > 0 && frame + 1 < logits.count else { return Double(frame) }
            let left = Double(logits[frame - 1])
            let center = Double(logits[frame])
            let right = Double(logits[frame + 1])
            let denom = left - 2.0 * center + right
            if abs(denom) > 1e-9 {
                let shift = min(max(0.5 * (left - right) / denom, -0.5), 0.5)
                return Double(frame) + shift
            }
            return Double(frame)
        }
    }

    public static func tempoFromBeats(_ beats: [Double]) -> Double {
        guard beats.count >= minNeuralBeats else { return 0 }
        let gaps = (0..<(beats.count - 1)).map { beats[$0 + 1] - beats[$0] }
        let rough = median(gaps)
        guard rough > 0 else { return 0 }
        let kept = gaps.filter { abs($0 - rough) <= rough * 0.2 }
        let interval = median(kept.count >= 4 ? kept : gaps)
        guard interval > 0 else { return 0 }
        let bpm = 60.0 / interval
        return (bpm >= minTempoBpm && bpm <= maxTempoBpm) ? bpm : 0
    }

    public static func computeBeatConfidence(beats: [Double], peakLogits: [Double]) -> Double {
        guard beats.count >= minNeuralBeats else { return 0 }
        let gaps = (0..<(beats.count - 1)).map { beats[$0 + 1] - beats[$0] }
        let interval = median(gaps)
        guard interval > 0 else { return 0 }
        let regular = Double(gaps.filter { abs($0 - interval) <= interval * 0.1 }.count) / Double(gaps.count)
        let strength = 1.0 / (1.0 + exp(-(median(peakLogits) - 0.5)))
        return min(max(0.35 + 0.40 * regular + 0.25 * strength, 0.0), 0.95)
    }

    public static func inferDownbeatsFallback(_ beats: [Double]) -> [Double] {
        stride(from: 0, to: beats.count, by: 4).map { beats[$0] }
    }

    /// Lightweight onset-comb fallback when `beat_this` ONNX is not yet available.
    public static func dspRhythmFallback(monoSamples: [Float], sampleRate: Int, offsetSeconds: Double) -> LiquidMixBeatGrid? {
        guard sampleRate >= 8000, monoSamples.count >= sampleRate * 6 else { return nil }
        let hop = max(128, sampleRate / 100) // ~100 Hz envelope
        let frameCount = monoSamples.count / hop
        guard frameCount >= 200 else { return nil }

        var flux = [Double](repeating: 0, count: frameCount)
        var prevE = 0.0
        for f in 0..<frameCount {
            let start = f * hop
            var e = 0.0
            for i in 0..<hop where start + i < monoSamples.count {
                let s = Double(monoSamples[start + i])
                e += s * s
            }
            e = sqrt(e / Double(hop))
            flux[f] = max(0.0, e - prevE)
            prevE = e
        }

        let envRate = Double(sampleRate) / Double(hop)
        let minLag = max(8, Int(floor(envRate * 60.0 / 168.0)))
        let maxLag = min(frameCount / 3, Int(ceil(envRate * 60.0 / 72.0)))
        guard maxLag > minLag else { return nil }

        var bestLag = minLag
        var bestScore = -1.0
        for lag in minLag...maxLag {
            var acc = 0.0
            for i in 0..<(frameCount - lag) {
                acc += flux[i] * flux[i + lag]
            }
            if acc > bestScore {
                bestScore = acc
                bestLag = lag
            }
        }

        let period = Double(bestLag) / envRate
        guard period > 0.25 else { return nil }
        let bpm = 60.0 / period

        // Pick best phase offset
        var bestPhase = 0.0
        var bestPhaseScore = -1.0
        let periodFrames = Double(bestLag)
        var ph = 0.0
        while ph < periodFrames {
            var sum = 0.0
            var cnt = 0
            var pos = ph
            while Int(pos) < flux.count {
                sum += flux[Int(pos)]
                cnt += 1
                pos += periodFrames
            }
            let avg = cnt > 0 ? sum / Double(cnt) : 0
            if avg > bestPhaseScore {
                bestPhaseScore = avg
                bestPhase = ph / envRate
            }
            ph += 0.5
        }

        var beats: [Double] = []
        var t = bestPhase
        let maxT = Double(monoSamples.count) / Double(sampleRate)
        while t < maxT {
            beats.append(offsetSeconds + t)
            t += period
        }
        guard beats.count >= 4 else { return nil }
        let downs = inferDownbeatsFallback(beats)
        let meanFlux = max(1e-6, flux.reduce(0, +) / Double(flux.count))
        let conf = min(max((bestPhaseScore / meanFlux - 1.0) * 0.35, 0.12), 0.72)

        return LiquidMixBeatGrid(
            beats: beats,
            downbeats: downs,
            bpm: bpm,
            beatInterval: period,
            firstBeat: beats[0],
            confidence: conf
        )
    }

    // MARK: - Goertzel Camelot Key Detection (Krumhansl Profiles)

    private static let majorKeyProfile: [Double] = [6.35, 2.23, 3.48, 2.33, 4.38, 4.09, 2.52, 5.19, 2.39, 3.66, 2.29, 2.88]
    private static let minorKeyProfile: [Double] = [6.33, 2.68, 3.52, 5.38, 2.60, 3.53, 2.54, 4.75, 3.98, 2.69, 3.34, 3.17]
    private static let majorCamelotHours: [Int] = [8, 3, 10, 5, 12, 7, 2, 9, 4, 11, 6, 1]
    private static let minorCamelotHours: [Int] = [5, 12, 7, 2, 9, 4, 11, 6, 1, 8, 3, 10]

    public static func estimateCamelotKey(monoSamples: [Float], sampleRate: Int) -> (key: String?, confidence: Float) {
        guard sampleRate >= 8000, monoSamples.count >= sampleRate * 2 else { return (nil, 0) }
        let frameLen = 2048
        var chroma = [Double](repeating: 0, count: 12)
        let hops = min(16, max(1, monoSamples.count / frameLen))
        let step = max(frameLen, (monoSamples.count - frameLen) / max(1, hops))

        for h in 0..<hops {
            let start = h * step
            if start + frameLen > monoSamples.count { break }
            for pc in 0..<12 {
                var energy = 0.0
                for oct in 3...5 {
                    let midi = (oct + 1) * 12 + pc
                    let freq = 440.0 * pow(2.0, Double(midi - 69) / 12.0)
                    if freq >= Double(sampleRate) * 0.42 { continue }
                    let omega = 2.0 * .pi * freq / Double(sampleRate)
                    let coeff = 2.0 * cos(omega)
                    var s0 = 0.0, s1 = 0.0, s2 = 0.0
                    for i in 0..<frameLen {
                        s0 = Double(monoSamples[start + i]) + coeff * s1 - s2
                        s2 = s1
                        s1 = s0
                    }
                    let power = s1 * s1 + s2 * s2 - coeff * s1 * s2
                    energy += max(0.0, power)
                }
                chroma[pc] += sqrt(energy)
            }
        }

        let sum = chroma.reduce(0, +)
        guard sum > 1e-9 else { return (nil, 0) }
        for i in 0..<12 { chroma[i] /= sum }

        var bestCorr = -2.0
        var secondCorr = -2.0
        var bestKey = "8A"

        for root in 0..<12 {
            let majCorr = pearsonChroma(chroma, majorKeyProfile, root: root)
            if majCorr > bestCorr {
                secondCorr = bestCorr
                bestCorr = majCorr
                bestKey = "\(majorCamelotHours[root])B"
            } else if majCorr > secondCorr {
                secondCorr = majCorr
            }

            let minCorr = pearsonChroma(chroma, minorKeyProfile, root: root)
            if minCorr > bestCorr {
                secondCorr = bestCorr
                bestCorr = minCorr
                bestKey = "\(minorCamelotHours[root])A"
            } else if minCorr > secondCorr {
                secondCorr = minCorr
            }
        }

        let conf = bestCorr > 0
            ? min(max(0.45 * bestCorr + 1.8 * max(0.0, bestCorr - secondCorr), 0.0), 1.0)
            : 0.0
        return (bestKey, Float(conf))
    }

    public static func isHarmonicallyCompatible(_ keyA: String?, _ keyB: String?) -> Bool {
        guard let (hA, mA) = parseCamelot(keyA), let (hB, mB) = parseCamelot(keyB) else {
            return false
        }
        if hA == hB { return true }
        if mA == mB {
            let dist = abs(hA - hB)
            return dist == 1 || dist == 11
        }
        return false
    }

    public static func parseCamelot(_ key: String?) -> (hour: Int, mode: Character)? {
        guard let raw = key?.trimmingCharacters(in: .whitespacesAndNewlines), raw.count >= 2 else { return nil }
        guard let last = raw.last else { return nil }
        let mode = Character(last.uppercased())
        guard mode == "A" || mode == "B" else { return nil }
        guard let num = Int(raw.dropLast()), num >= 1 && num <= 12 else { return nil }
        return (num, mode)
    }

    public static func camelotIndex(from key: String?) -> Int {
        guard let (hour, mode) = parseCamelot(key) else { return -1 }
        return (mode == "B" ? 12 : 0) + (hour - 1)
    }

    public static func camelotString(from index: Int) -> String {
        guard index >= 0 && index < 24 else { return "8A" }
        let mode = index >= 12 ? "B" : "A"
        let hour = (index % 12) + 1
        return "\(hour)\(mode)"
    }

    private static func pearsonChroma(_ chroma: [Double], _ profile: [Double], root: Int) -> Double {
        let n = 12
        var meanA = 0.0
        var meanB = 0.0
        for i in 0..<n {
            meanA += chroma[(root + i) % n]
            meanB += profile[i]
        }
        meanA /= Double(n)
        meanB /= Double(n)

        var num = 0.0
        var denA = 0.0
        var denB = 0.0
        for i in 0..<n {
            let da = chroma[(root + i) % n] - meanA
            let db = profile[i] - meanB
            num += da * db
            denA += da * da
            denB += db * db
        }
        let denom = sqrt(denA * denB)
        return denom > 1e-12 ? num / denom : 0
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        return sorted[sorted.count / 2]
    }
}
