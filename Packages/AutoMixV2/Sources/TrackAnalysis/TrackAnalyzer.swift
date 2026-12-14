// Path: Packages/AutoMixV2/Sources/TrackAnalysis/TrackAnalyzer.swift

@preconcurrency import AVFAudio
import Accelerate
import CryptoKit
import Foundation
import MixModels

public enum TrackAnalysisError: Error, Sendable, Equatable {
    case invalidAudioFormat
    case cannotCreateConverter
    case cannotCreateBuffer
    case conversionFailed(String)
    case noAudioSamples
}

public actor TrackAnalyzer {
    private let storageDirectory: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(storageDirectory: URL) {
        self.storageDirectory = storageDirectory
    }

    public func profile(for id: TrackID, fileURL: URL) async throws -> TrackProfile {
        try FileManager.default.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let destination = profileURL(for: id)
        if let data = try? Data(contentsOf: destination),
           let cached = try? decoder.decode(TrackProfile.self, from: data),
           cached.profileVersion == TrackProfile.currentVersion,
           // Field 1145: a prior bpm0 write poisoned every Automix pair forever.
           cached.bpm > 30 {
            return cached
        }
        // Drop stale bpm0 / unreadable cache so the next analyze can replace it.
        try? FileManager.default.removeItem(at: destination)
        let worker = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try TrackAnalysisComputer.analyze(id: id, fileURL: fileURL)
        }
        let profile = try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        // Never persist a dead profile — Automix would lock rate=1 / bpm0 for good.
        guard profile.bpm > 30 else {
            throw TrackAnalysisError.noAudioSamples
        }
        let data = try encoder.encode(profile)
        try data.write(to: destination, options: .atomic)
        return profile
    }

    public func removeProfile(for id: TrackID) throws {
        let url = profileURL(for: id)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func profileURL(for id: TrackID) -> URL {
        let digest = SHA256.hash(data: Data(id.raw.utf8)).map { String(format: "%02x", $0) }.joined()
        return storageDirectory.appendingPathComponent(digest).appendingPathExtension("json")
    }

    public static func defaultStorageDirectory() throws -> URL {
        let root = try FileManager.default.url(for: .applicationSupportDirectory,
                                               in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        return root.appendingPathComponent("profiles", isDirectory: true)
    }
}

public enum TrackAnalysisAlgorithms {
    public static func estimateTempo(samples: [Float], sampleRate: Double) -> (bpm: Float, confidence: Float) {
        TempoDetector.estimate(samples: samples, sampleRate: sampleRate)
    }
}

private enum TrackAnalysisComputer {
    static func analyze(id: TrackID, fileURL: URL) throws -> TrackProfile {
        try Task.checkCancellation()
        // Never open the live playback URL — AVAudioEngine / AVPlayer holding the
        // same cache throws Foundation._GenericObjCError 0 and leaves Automix on bpm0.
        let (analysisURL, scratch) = try preparePrivateAnalysisURL(fileURL)
        defer {
            if let scratch {
                try? FileManager.default.removeItem(at: scratch)
            }
        }
        let source = try openAnalysisFile(analysisURL)
        let sourceRate = source.processingFormat.sampleRate
        guard sourceRate > 0 else { throw TrackAnalysisError.invalidAudioFormat }
        let duration = Double(source.length) / sourceRate

        let analysisSampleRate = 22_050.0
        let rhythm = try AudioDecoder.decodeMono(fileURL: analysisURL, sampleRate: analysisSampleRate)
        // Rhythm and loudness use the same mono rate. Share the immutable PCM
        // instead of decoding the complete track a second time.
        let loudness = rhythm
        try Task.checkCancellation()
        guard !rhythm.isEmpty, !loudness.isEmpty else { throw TrackAnalysisError.noAudioSamples }

        let tempo = TempoDetector.grid(samples: rhythm, sampleRate: analysisSampleRate)
        let beats = tempo.beats
        let downbeats = tempo.downbeats
        let phraseStarts = downbeats.enumerated().compactMap { index, value in index % 8 == 0 ? value : nil }
        try Task.checkCancellation()

        let weighted = LoudnessMeter.kWeighted(loudness, sampleRate: analysisSampleRate)
        let loudnessResult = LoudnessMeter.measure(weighted, sampleRate: analysisSampleRate)
        let energy = EnergyMeter.curve(loudness, sampleRate: analysisSampleRate)
        let hasFade = EnergyMeter.hasFadeOut(loudness, sampleRate: analysisSampleRate)
        let endsSilent = EnergyMeter.endsInSilence(loudness, sampleRate: analysisSampleRate)
        let segments = CueDetector.segments(energy: energy, duration: duration, downbeats: downbeats, endsSilent: endsSilent)
        let cues = CueDetector.cues(duration: duration, energy: energy,
                                    downbeats: downbeats, phrases: phraseStarts,
                                    hasFadeOut: hasFade)
        let stability = tempo.stability
        let confidence = Confidence(bpm: tempo.confidence, downbeats: tempo.barConfidence, key: 0)
        let mixable = confidence.bpm >= 0.40 && stability >= 0.60 && beats.count >= 16

        return TrackProfile(trackID: id, durationSec: duration,
                            sourceSampleRate: sourceRate, sourceBitrateKbps: nil,
                            bpm: tempo.bpm, beatsSec: beats, downbeatsSec: downbeats,
                            phraseStartsSec: phraseStarts, tempoStability: stability,
                            camelotKey: nil, integratedLUFS: loudnessResult.integrated,
                            loudnessCurveLUFS: loudnessResult.curve, energyCurve: energy,
                            hasFadeOut: hasFade, endsInSilence: endsSilent,
                            vocalPresence: [], segments: segments,
                            mixInSec: cues.mixIn, mixOutSec: cues.mixOut,
                            mixable: mixable, confidence: confidence)
    }

    /// Private copy so BPM analysis never races the live Automix deck on the same path.
    /// Never falls back to the live URL — that throws GenericObjCError 0 under playback.
    private static func preparePrivateAnalysisURL(_ fileURL: URL) throws -> (URL, URL?) {
        let ext = fileURL.pathExtension.isEmpty ? "audio" : fileURL.pathExtension
        let copy = FileManager.default.temporaryDirectory
            .appendingPathComponent("sonivo-analyze-\(UUID().uuidString).\(ext)")
        do {
            try FileManager.default.copyItem(at: fileURL, to: copy)
        } catch {
            try? FileManager.default.removeItem(at: copy)
            throw TrackAnalysisError.conversionFailed(
                "Private analysis copy failed: \(error.localizedDescription)"
            )
        }
        guard (try? openAnalysisFile(copy)) != nil else {
            try? FileManager.default.removeItem(at: copy)
            throw TrackAnalysisError.invalidAudioFormat
        }
        return (copy, copy)
    }

    private static func openAnalysisFile(_ url: URL) throws -> AVAudioFile {
        if let converting = try? AVAudioFile(
            forReading: url,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        ), converting.length > 0 {
            return converting
        }
        let plain = try AVAudioFile(forReading: url)
        guard plain.length > 0 else { throw TrackAnalysisError.invalidAudioFormat }
        return plain
    }
}

private enum AudioDecoder {
    static func decodeMono(fileURL: URL, sampleRate: Double) throws -> [Float] {
        let file: AVAudioFile
        if let converting = try? AVAudioFile(
            forReading: fileURL,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        ), converting.length > 0 {
            file = converting
        } else {
            file = try AVAudioFile(forReading: fileURL)
        }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: sampleRate, channels: 1,
                                         interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: format) else {
            throw TrackAnalysisError.cannotCreateConverter
        }
        var result: [Float] = []
        var reachedEnd = false
        while !reachedEnd {
            try Task.checkCancellation()
            guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_768) else {
                throw TrackAnalysisError.cannotCreateBuffer
            }
            var inputError: Error?
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { requested, inputStatus in
                if file.framePosition >= file.length {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                let count = max(1, min(requested, 4_096))
                guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: count) else {
                    inputError = TrackAnalysisError.cannotCreateBuffer
                    inputStatus.pointee = .noDataNow
                    return nil
                }
                do {
                    try file.read(into: input, frameCount: count)
                    if input.frameLength == 0 {
                        inputStatus.pointee = .endOfStream
                        return nil
                    }
                    inputStatus.pointee = .haveData
                    return input
                } catch {
                    inputError = error
                    inputStatus.pointee = .noDataNow
                    return nil
                }
            }
            if let inputError { throw inputError }
            if status == .error {
                throw TrackAnalysisError.conversionFailed(error?.localizedDescription ?? "Audio conversion failed")
            }
            reachedEnd = status == .endOfStream
            if output.frameLength > 0, let channel = output.floatChannelData?[0] {
                result.append(contentsOf: UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
            } else if !reachedEnd {
                throw TrackAnalysisError.conversionFailed("Converter made no progress")
            }
        }
        return result
    }
}

private enum TempoDetector {
    struct Grid {
        var bpm: Float = 0
        var confidence: Float = 0
        var stability: Float = 0
        var barConfidence: Float = 0
        var beats: [Double] = []
        var downbeats: [Double] = []
    }

    private static let hop = 256
    private static let frame = 1_024

    static func estimate(samples: [Float], sampleRate: Double) -> (bpm: Float, confidence: Float) {
        let result = grid(samples: samples, sampleRate: sampleRate)
        return (result.bpm, result.confidence)
    }

    static func grid(samples: [Float], sampleRate: Double) -> Grid {
        guard sampleRate.isFinite, sampleRate >= 8_000, sampleRate <= 384_000,
              samples.count > 2_048 else { return Grid() }
        let low = Biquad.lowPass(frequency: 160, sampleRate: sampleRate).process(samples)
        let onset = attacks(samples, bass: low)
        let onsetRate = sampleRate / Double(hop)
        let (lag, confidence) = period(onset, onsetRate: onsetRate)
        guard lag > 0 else { return Grid() }
        let seconds = lag / onsetRate
        let (phase, stability) = alignment(onset, lag: lag)
        // An attack enters a trailing RMS window in its final hop.
        let delay = Double(frame) / Double(hop) - 0.5
        var start = (phase + delay).truncatingRemainder(dividingBy: lag) / onsetRate
        if seconds - start < 0.5 / onsetRate { start = 0 }
        let beats = Array(stride(from: start, to: Double(samples.count) / sampleRate, by: seconds))
        let bar = downbeatPhase(low: low, sampleRate: sampleRate, beats: beats)
        let downbeats = beats.enumerated().compactMap { $0.offset % 4 == bar.phase ? $0.element : nil }
        return Grid(bpm: Float(60 / seconds), confidence: confidence, stability: stability,
                    barConfidence: min(confidence, stability, bar.confidence),
                    beats: beats, downbeats: downbeats)
    }

    private static func attacks(_ samples: [Float], bass: [Float]) -> [Float] {
        // A snare or hi-hat can arrive over a sustained bass note. Measure
        // positive changes separately so that one band cannot mask another.
        var onset: [Float] = []
        onset.reserveCapacity(samples.count / hop)
        var previous: Float = 0, previousHigh: Float = 0, previousBass: Float = 0
        var difference = [Float](repeating: 0, count: frame)
        func rise(_ data: UnsafePointer<Float>, _ gain: Float, _ last: inout Float) -> Float {
            var square: Float = 0
            vDSP_svesq(data, 1, &square, vDSP_Length(frame))
            let level = log1p(sqrt(max(square / Float(frame), 0)) * gain)
            let delta = max(0, level - last)
            last = level
            return delta
        }
        samples.withUnsafeBufferPointer { pcm in
            bass.withUnsafeBufferPointer { low in
                guard let base = pcm.baseAddress, let bassBase = low.baseAddress else { return }
                for i in stride(from: 0, to: samples.count - frame, by: hop) {
                    let input = base.advanced(by: i)
                    vDSP_vsub(input, 1, input.advanced(by: 1), 1, &difference, 1, vDSP_Length(frame))
                    let wide = rise(input, 100, &previous)
                    let high = rise(difference, 1_000, &previousHigh)
                    let kick = rise(bassBase.advanced(by: i), 100, &previousBass)
                    onset.append(wide + high + 0.4 * kick)
                }
            }
        }
        return onset
    }

    private static func period(_ onset: [Float], onsetRate: Double) -> (Double, Float) {
        let minLag = max(1, Int(onsetRate * 60 / 200))
        let maxLag = min(onset.count / 2, Int(onsetRate * 60 / 60))
        // Very short clips can have onsets but not enough data for one valid lag.
        guard maxLag >= minLag else { return (0, 0) }
        func correlation(_ lag: Int) -> Double {
            guard lag < onset.count else { return 0 }
            var sum: Float = 0
            onset.withUnsafeBufferPointer { data in
                guard let base = data.baseAddress else { return }
                vDSP_dotpr(base, 1, base.advanced(by: lag), 1, &sum, vDSP_Length(onset.count - lag))
            }
            return Double(sum)
        }
        let scores = (0...(4 * maxLag + 3)).map { $0 < minLag - 1 ? 0.0 : correlation($0) }
        func support(near center: Int) -> Double {
            let range = (center - 2)...(center + 2)
            let peak = range.max(by: { scores[$0] < scores[$1] }) ?? center
            return scores[peak] + max(scores[peak - 1], scores[peak + 1])
        }
        var candidates: [(lag: Int, strength: Double, score: Double)] = []
        for lag in minLag...maxLag {
            guard scores[lag] > 0, scores[lag] >= scores[lag - 1], scores[lag] >= scores[lag + 1] else { continue }
            // A fractional beat splits the peak between two adjacent lags.
            let sum = scores[lag] + max(scores[lag - 1], scores[lag + 1])
            let bpm = 60 * onsetRate / Double(lag)
            let prior = exp(-0.5 * pow(log(bpm / 120) / 0.45, 2))
            let bar = max(support(near: 3 * lag), support(near: 4 * lag))
            let combined = 0.5 * sum + 0.25 * (support(near: 2 * lag) + bar)
            candidates.append((lag, sum, combined * (0.75 + 0.25 * prior)))
        }
        guard let primary = candidates.max(by: { $0.score < $1.score }), primary.score > 0 else { return (0, 0) }
        // Use unweighted evidence here. Applying the 120 BPM prior again can
        // turn 174 into 87 even with strong, regularly spaced intervening hits.
        let halves = candidates.filter { abs(2 * $0.lag - primary.lag) <= 2 }
        var best = primary
        if let half = halves.max(by: { $0.strength < $1.strength }),
           half.strength >= primary.strength * 0.92 { best = half }
        // A peak at two or three beats supports the same pulse train.
        let separated = candidates.filter { candidate in
            let multiple = max(1, (candidate.lag + best.lag / 2) / best.lag)
            return abs(candidate.lag - multiple * best.lag) > 2
        }
        let second = separated.max(by: { $0.score < $1.score })?.score ?? 0
        let ratio = best.score / max(second, best.score * 0.01)
        let confidence = Float(min(1, max(0, (ratio - 1) * 2.5 + 0.65)))
        // Double the baseline progressively, keeping the search local to avoid
        // jumping to a neighbouring beat. At 128 beats one hop is ~0.09 ms/beat.
        var lag = Double(best.lag)
        for count in [1, 2, 4, 8, 16, 32, 64, 128] {
            let center = Int((lag * Double(count)).rounded())
            guard center + 3 < onset.count, center <= onset.count / 2 + 1 else { break }
            let peak = ((center - 2)...(center + 2)).map { ($0, correlation($0)) }
            guard let winner = peak.max(by: { $0.1 < $1.1 }), winner.1 > best.score * 0.10 else { break }
            var mass = 0.0, moment = 0.0
            for (offset, value) in peak where abs(offset - winner.0) <= 1 {
                mass += value
                moment += Double(offset) * value
            }
            lag = moment / mass / Double(count)
        }
        return (lag, confidence)
    }

    private static func alignment(_ onset: [Float], lag: Double) -> (Double, Float) {
        // Fold onset energy by beat position and check agreement across 16-beat blocks.
        let bins = 64
        var total = Array(repeating: Float(0), count: bins)
        let blockCount = Double(onset.count) / (16 * lag)
        var blocks = Array(repeating: total, count: Int(ceil(blockCount)))
        for (i, value) in onset.enumerated() where value > 0 {
            let beat = Double(i) / lag
            let bin = Int((beat * Double(bins)).rounded()) % bins
            let block = min(Int(beat / 16), blocks.count - 1)
            for offset in -3...3 {
                let index = (bin + offset + bins) % bins
                let weight = value * Float(4 - abs(offset))
                total[index] += weight
                blocks[block][index] += weight
            }
        }
        let best = total.indices.max(by: { total[$0] < total[$1] }) ?? 0
        var support: Float = 0
        for (index, block) in blocks.enumerated() {
            let peak = block.max() ?? 0
            let mean = block.reduce(0, +) / Float(bins)
            guard peak > mean else { continue }
            let local = (-2...2).map { block[(best + $0 + bins) % bins] }.max() ?? 0
            let weight = Float(min(1, blockCount - Double(index)))
            support += weight * max(0, (local - mean) / (peak - mean))
        }
        return (Double(best) * lag / Double(bins), min(1, support / max(1, Float(blockCount))))
    }

    private static func downbeatPhase(low: [Float], sampleRate: Double, beats: [Double]) -> (phase: Int, confidence: Float) {
        guard beats.count >= 4 else { return (0, 0) }
        var scores = Array(repeating: Float(0), count: 4)
        // Average complete groups only. A single bass sample can sit at a zero crossing.
        for (index, time) in beats.prefix(beats.count / 4 * 4).enumerated() {
            let lo = max(0, Int((time - 0.020) * sampleRate))
            let hi = min(low.count, Int((time + 0.080) * sampleRate))
            guard hi > lo else { continue }
            let energy = low[lo..<hi].reduce(Float(0)) { $0 + $1 * $1 }
            scores[index % 4] += sqrt(energy / Float(hi - lo))
        }
        let phase = scores.indices.max(by: { scores[$0] < scores[$1] }) ?? 0
        let runnerUp = scores.sorted(by: >)[1]
        let contrast = (scores[phase] - runnerUp) / max(1e-8, scores[phase])
        return (phase, min(1, 0.55 + 2 * contrast))
    }
}

private enum LoudnessMeter {
    static func kWeighted(_ samples: [Float], sampleRate: Double) -> [Float] {
        var highPassed = Biquad.highPass(frequency: 38, sampleRate: sampleRate).process(samples)
        highPassed = Biquad.highShelf(frequency: 1_500, gainDB: 4, sampleRate: sampleRate).process(highPassed)
        return highPassed
    }

    static func measure(_ samples: [Float], sampleRate: Double) -> (integrated: Float, curve: [Float]) {
        let window = max(1, Int(sampleRate * 0.4))
        let step = max(1, Int(sampleRate * 0.1))
        var blocks: [(lufs: Float, energy: Double)] = []
        var start = 0
        while start + window <= samples.count {
            let energy = samples[start..<(start + window)].reduce(0.0) { $0 + Double($1 * $1) } / Double(window)
            let lufs = Float(-0.691 + 10 * log10(max(energy, 1e-12)))
            if lufs >= -70 { blocks.append((lufs, energy)) }
            start += step
        }
        guard !blocks.isEmpty else { return (-70, []) }
        let ungatedEnergy = blocks.map(\.energy).reduce(0, +) / Double(blocks.count)
        let ungated = Float(-0.691 + 10 * log10(max(ungatedEnergy, 1e-12)))
        let gated = blocks.filter { $0.lufs >= ungated - 10 }
        let chosen = gated.isEmpty ? blocks : gated
        let energy = chosen.map(\.energy).reduce(0, +) / Double(chosen.count)
        let integrated = Float(-0.691 + 10 * log10(max(energy, 1e-12)))
        let second = max(1, Int(sampleRate))
        var curve: [Float] = []
        for offset in stride(from: 0, to: samples.count, by: second) {
            let end = min(samples.count, offset + second)
            let e = samples[offset..<end].reduce(0.0) { $0 + Double($1 * $1) } / Double(max(1, end - offset))
            curve.append(Float(-0.691 + 10 * log10(max(e, 1e-12))))
        }
        return (integrated, curve)
    }
}

private struct Biquad {
    let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double

    func process(_ input: [Float]) -> [Float] {
        var output = Array(repeating: Float(0), count: input.count)
        var x1 = 0.0, x2 = 0.0, y1 = 0.0, y2 = 0.0
        for i in input.indices {
            let x = Double(input[i])
            let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            output[i] = Float(y)
            x2 = x1; x1 = x; y2 = y1; y1 = y
        }
        return output
    }

    static func lowPass(frequency: Double, sampleRate: Double) -> Biquad {
        let q = 0.70710678, w = 2 * Double.pi * frequency / sampleRate
        let c = cos(w), alpha = sin(w) / (2 * q), a0 = 1 + alpha
        return Biquad(b0: (1 - c) / 2 / a0, b1: (1 - c) / a0,
                      b2: (1 - c) / 2 / a0, a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }

    static func highPass(frequency: Double, sampleRate: Double) -> Biquad {
        let q = 0.70710678, w = 2 * Double.pi * frequency / sampleRate
        let c = cos(w), alpha = sin(w) / (2 * q), a0 = 1 + alpha
        return Biquad(b0: (1 + c) / 2 / a0, b1: -(1 + c) / a0,
                      b2: (1 + c) / 2 / a0, a1: -2 * c / a0, a2: (1 - alpha) / a0)
    }

    static func highShelf(frequency: Double, gainDB: Double, sampleRate: Double) -> Biquad {
        let a = pow(10, gainDB / 40), w = 2 * Double.pi * frequency / sampleRate
        let c = cos(w), s = sin(w), alpha = s / 2 * sqrt(2), root = 2 * sqrt(a) * alpha
        let a0 = (a + 1) - (a - 1) * c + root
        return Biquad(b0: a * ((a + 1) + (a - 1) * c + root) / a0,
                      b1: -2 * a * ((a - 1) + (a + 1) * c) / a0,
                      b2: a * ((a + 1) + (a - 1) * c - root) / a0,
                      a1: 2 * ((a - 1) - (a + 1) * c) / a0,
                      a2: ((a + 1) - (a - 1) * c - root) / a0)
    }
}

private enum EnergyMeter {
    static func curve(_ samples: [Float], sampleRate: Double) -> [Float] {
        let size = max(1, Int(sampleRate))
        var raw: [Float] = []
        for offset in stride(from: 0, to: samples.count, by: size) {
            let end = min(samples.count, offset + size)
            let square = samples[offset..<end].reduce(Float(0)) { $0 + $1 * $1 }
            raw.append(sqrt(square / Float(max(1, end - offset))))
        }
        let sorted = raw.sorted()
        let p95 = sorted.isEmpty ? 1 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        return raw.map { min(1, max(0, $0 / max(p95, 1e-8))) }
    }

    static func endsInSilence(_ samples: [Float], sampleRate: Double) -> Bool {
        let count = min(samples.count, max(1, Int(sampleRate * 0.5)))
        guard count > 0 else { return true }
        let square = samples.suffix(count).reduce(Float(0)) { $0 + $1 * $1 }
        let rms = sqrt(square / Float(count))
        return 20 * log10(max(rms, 1e-8)) < -40
    }

    static func hasFadeOut(_ samples: [Float], sampleRate: Double) -> Bool {
        let seconds = min(10, Int(Double(samples.count) / sampleRate))
        guard seconds >= 5 else { return false }
        let start = samples.count - Int(Double(seconds) * sampleRate)
        var db: [Float] = []
        for second in 0..<seconds {
            let lo = start + Int(Double(second) * sampleRate)
            let hi = min(samples.count, lo + Int(sampleRate))
            let square = samples[lo..<hi].reduce(Float(0)) { $0 + $1 * $1 }
            db.append(20 * log10(max(sqrt(square / Float(max(1, hi - lo))), 1e-8)))
        }
        let drop = (db.first ?? 0) - (db.last ?? 0)
        let falling = zip(db, db.dropFirst()).filter { $1 <= $0 + 1.5 }.count
        return drop >= 12 && falling >= db.count - 2
    }
}

private enum CueDetector {
    static func detectStructuralEvents(energy: [Float], duration: Double, downbeats: [Double]) -> (drops: [Double], breakdowns: [Double]) {
        guard energy.count >= 4 else { return ([], []) }
        var drops: [Double] = []
        var breakdowns: [Double] = []
        let window = 2
        for i in window..<(energy.count - window) {
            let prevAvg = (energy[(i - window)..<i].reduce(0, +)) / Float(window)
            let nextAvg = (energy[i..<(i + window)].reduce(0, +)) / Float(window)
            let delta = nextAvg - prevAvg
            let sec = Double(i)
            // Drop: steep positive energy jump into high energy
            if delta > 0.18 && nextAvg > 0.40 {
                let snapped = nearest(sec, in: downbeats) ?? sec
                if !drops.contains(where: { abs($0 - snapped) < 8.0 }) {
                    drops.append(snapped)
                }
            }
            // Breakdown: steep negative energy drop into lower energy
            if delta < -0.20 && nextAvg < 0.55 {
                let snapped = nearest(sec, in: downbeats) ?? sec
                if !breakdowns.contains(where: { abs($0 - snapped) < 8.0 }) {
                    breakdowns.append(snapped)
                }
            }
        }
        return (drops, breakdowns)
    }

    static func segments(energy: [Float], duration: Double, downbeats: [Double], endsSilent: Bool) -> [Segment] {
        guard !energy.isEmpty else { return [Segment(startSec: 0, endSec: duration, type: .unknown)] }
        let (drops, breakdowns) = detectStructuralEvents(energy: energy, duration: duration, downbeats: downbeats)
        var result: [Segment] = []
        let first = energy.firstIndex(where: { $0 >= 0.3 }) ?? 0
        if first > 0 { result.append(Segment(startSec: 0, endSec: Double(first), type: .intro)) }
        for dropSec in drops {
            result.append(Segment(startSec: dropSec, endSec: min(duration, dropSec + 16.0), type: .drop))
        }
        for brkSec in breakdowns {
            result.append(Segment(startSec: brkSec, endSec: min(duration, brkSec + 16.0), type: .breakdown))
        }
        let last = energy.lastIndex(where: { $0 >= 0.3 }) ?? max(0, energy.count - 1)
        if last + 1 < Int(duration) || endsSilent {
            result.append(Segment(startSec: Double(last + 1), endSec: duration, type: .outro))
        }
        result.sort { $0.startSec < $1.startSec }
        return result.isEmpty ? [Segment(startSec: 0, endSec: duration, type: .unknown)] : result
    }

    static func cues(duration: Double, energy: [Float], downbeats: [Double],
                     phrases: [Double], hasFadeOut: Bool) -> (mixIn: Double, mixOut: Double) {
        let (drops, breakdowns) = detectStructuralEvents(energy: energy, duration: duration, downbeats: downbeats)

        // 1. Mix In:
        // If track has an early drop at 12s-45s, mix-in with a 16s buildup lead so the drop hits on the handoff
        var mixIn: Double = 0
        if let earlyDrop = drops.first(where: { $0 >= 12.0 && $0 <= 45.0 }) {
            let targetIn = max(0, earlyDrop - 16.0)
            mixIn = nearest(targetIn, in: downbeats) ?? targetIn
        } else {
            let firstEnergy = energy.firstIndex(where: { $0 >= 0.3 }).map(Double.init) ?? 0
            let candidateIn = min(30, firstEnergy)
            mixIn = nearest(candidateIn, in: downbeats) ?? candidateIn
        }

        // 2. Mix Out:
        // Look for breakdown or late phrase boundary in the final 25-60s instead of fading in silence
        let lower = max(0, duration - 60), upper = max(lower, duration - 4)
        var candidateOut = upper
        if let lateBreakdown = breakdowns.last(where: { $0 >= lower && $0 <= upper }) {
            candidateOut = lateBreakdown
        } else if let latePhrase = phrases.last(where: { $0 >= lower && $0 <= upper }) {
            candidateOut = latePhrase
        } else if hasFadeOut {
            candidateOut = max(lower, duration - 16)
        } else {
            let energeticEnd = energy.lastIndex(where: { $0 >= 0.3 }).map { Double($0) } ?? upper
            candidateOut = min(upper, energeticEnd)
        }

        let finalOut = nearest(candidateOut, in: downbeats) ?? candidateOut
        return (mixIn, min(upper, max(lower, finalOut)))
    }

    static func nearest(_ value: Double, in values: [Double]) -> Double? {
        values.min(by: { abs($0 - value) < abs($1 - value) })
    }
}
