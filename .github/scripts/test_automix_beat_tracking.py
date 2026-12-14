"""Exercise the actual Accelerate detector with known beat and bar times."""
import pathlib
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
SOURCE = ROOT / 'Packages/AutoMixV2/Sources/TrackAnalysis/TrackAnalyzer.swift'


class BeatTrackingTests(unittest.TestCase):
    @unittest.skipUnless(sys.platform == 'darwin' and shutil.which('swiftc'), 'Needs Accelerate')
    def test_tempo_phase_drift_and_ambiguity(self):
        code = SOURCE.read_text(encoding='utf-8')
        main = 'import Foundation\nimport Accelerate\n'
        main += code[code.index('private enum TempoDetector'):code.index('private enum LoudnessMeter')]
        main += code[code.index('private struct Biquad'):code.index('private enum EnergyMeter')]
        main += r'''
let sr = 22_050.0
let duration = 210.0
let pulse = (0..<220).map { Float(exp(-Double($0) / 35)) }

func check(_ condition: Bool, _ message: String) {
    if !condition { print("grid failure: \(message)"); exit(1) }
}

func f1(_ actual: [Double], _ expected: [Double]) -> Double {
    var i = 0, j = 0, hits = 0
    while i < actual.count && j < expected.count {
        let delta = actual[i] - expected[j]
        if abs(delta) <= 0.070 { hits += 1; i += 1; j += 1 }
        else if delta < 0 { i += 1 }
        else { j += 1 }
    }
    return Double(hits * 2) / Double(actual.count + expected.count)
}

func fixture(_ bpm: Double, firstBar: Int, offbeat: Float = 0,
             flat: Bool = false, jump: Bool = false) {
    let period = 60 / bpm
    let times = Array(stride(from: 0.137, to: duration, by: period))
    var pcm = [Float](repeating: 0, count: Int(sr * duration))
    var bars = [Double]()
    func add(_ time: Double, _ gain: Float) {
        let position = Int(time * sr)
        guard position < pcm.count else { return }
        for n in 0..<min(pulse.count, pcm.count - position) { pcm[position + n] += pulse[n] * gain }
    }
    let gains: [Float] = [1, 0.35, 0.7, 0.35]
    for (i, time) in times.enumerated() {
        let phase = (i + 4 - firstBar) % 4
        if phase == 0 { bars.append(time) }
        let shift = jump && time >= duration / 2 ? period * 0.33 : 0
        add(time + shift, flat ? 1 : gains[phase])
        if offbeat > 0 { add(time + period / 2, offbeat) }
    }
    let grid = TempoDetector.grid(samples: pcm, sampleRate: sr)
    let beatF1 = f1(grid.beats, times), barF1 = f1(grid.downbeats, bars)
    let lastError = abs((grid.beats.last ?? 0) - times.last!) * 1000
    print("grid fixture target=\(bpm) bpm=\(grid.bpm) stability=\(grid.stability) beatF1=\(beatF1) barF1=\(barF1) lastMs=\(lastError) flat=\(flat) jump=\(jump)")
    if jump {
        check(grid.bpm > 0 && grid.stability < 0.80, "phase jump must reject long blends")
        return
    }
    check(abs(Double(grid.bpm) - bpm) < 0.02, "wrong tempo at \(bpm)")
    check(grid.stability >= 0.90 && grid.confidence >= 0.70, "weak beat support at \(bpm)")
    check(beatF1 > 0.99 && lastError < 20, "beat drift at \(bpm)")
    if flat { check(grid.barConfidence < 0.65, "equal hits cannot identify bar one") }
    else { check(barF1 > 0.99 && grid.barConfidence >= 0.65, "wrong bar phase at \(bpm)") }
}

for (i, bpm) in [90.0, 110, 120, 124, 128, 135, 140, 150, 160, 174, 185].enumerated() {
    fixture(bpm, firstBar: i % 4)
}
fixture(87, firstBar: 2, offbeat: 0.08)
fixture(92.5, firstBar: 1, offbeat: 0.08)
fixture(128, firstBar: 0, flat: true)
fixture(120, firstBar: 0, jump: true)
for count in [0, 2300, 8000, 14000, 220500] {
    let empty = TempoDetector.grid(samples: [Float](repeating: 0, count: count), sampleRate: sr)
    check(empty.bpm == 0 && empty.beats.isEmpty && empty.confidence == 0, "silent input")
}
'''
        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp)
            swift = path / 'main.swift'
            binary = path / 'grid'
            swift.write_text(main, encoding='utf-8')
            build = subprocess.run(['swiftc', '-O', str(swift), '-o', str(binary)],
                                   capture_output=True, text=True, timeout=120)
            self.assertEqual(build.returncode, 0, build.stderr)
            result = subprocess.run([str(binary)], capture_output=True, text=True, timeout=60)
            print(result.stdout, flush=True)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == '__main__':
    unittest.main()
