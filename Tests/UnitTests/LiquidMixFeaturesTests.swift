import Foundation
import LiquidMix
import Testing

@Suite("LiquidMix feature extraction")
struct LiquidMixFeaturesTests {
    @Test("Windowed sinc resampler downsamples cleanly with finite samples")
    func windowedSincResample() {
        let srIn = 44_100
        let srOut = LiquidMixFeatures.sampleRate
        let mono = (0..<srIn).map { i in
            sin(Float(2.0 * .pi * 440.0 * Double(i) / Double(srIn)))
        }
        let resampled = LiquidMixResampler.resampleMono(mono, from: srIn, to: srOut)
        #expect(abs(resampled.count - srOut) <= 2)
        #expect(resampled.allSatisfy(\.isFinite))
    }

    @Test("LiquidMixNet features match 140 dimensions per 50 FPS frame")
    func liquidMixNetFeatures() {
        let sr = LiquidMixFeatures.sampleRate
        let count = sr * 6
        let mono = (0..<count).map { i -> Float in
            let t = Double(i) / Double(sr)
            return 0.5 * Float(sin(2.0 * .pi * 220.0 * t)) + 0.3 * Float(sin(2.0 * .pi * 440.0 * t))
        }
        let (feats, frames) = LiquidMixFeatures.compute(mono22050: mono)
        #expect(frames > 250)
        #expect(feats.count == frames * LiquidMixFeatures.featDim)
        #expect(feats.allSatisfy(\.isFinite))
    }

    @Test("BeatThis mel spectrogram produces finite 128-bin frames")
    func beatThisMelSpectrogram() {
        let sr = LiquidMixFeatures.sampleRate
        let count = sr * 5
        let mono = (0..<count).map { i -> Float in
            Float(sin(2.0 * .pi * 110.0 * Double(i) / Double(sr))) * 0.6
        }
        let (values, frames) = LiquidMixFeatures.computeBeatThisMel(mono22050: mono)
        #expect(frames > 200)
        #expect(values.count == frames * LiquidMixFeatures.mels)
        #expect(values.allSatisfy(\.isFinite))
    }
}
