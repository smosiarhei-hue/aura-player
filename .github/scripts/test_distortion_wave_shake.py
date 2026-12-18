"""Regression guards and native macOS Swift tests for Liquid Glass Distortion Wave on Home phone shake."""
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[2]


class DistortionWaveShakeTests(unittest.TestCase):
    def test_third_party_mit_license_notice_present(self):
        notice = (ROOT / 'ThirdPartyNotices/DistortionWaves-LICENSE.md').read_text(encoding='utf-8')
        self.assertIn('MIT License', notice)
        self.assertIn('Jakub Antalik', notice)

    def test_metal_shaders_define_lens_and_band_with_valid_msl(self):
        metal = (ROOT / 'Sonivo/DistortionWaveShaders.metal').read_text(encoding='utf-8')
        for token in [
            '[[ stitchable ]] half4 distortionWaveLens',
            'SwiftUI::Layer layer',
            'dwSpectrum',
            'dwFieldAt',
            '[[ stitchable ]] half4 distortionWaveBand',
            'dwContinuousRectSDF',
            'dwPerimeterAt',
            'dwRimThickness',
            'dwSrgbToOklab',
            'dwOklabToSRGB',
            'atan2(',
        ]:
            self.assertIn(token, metal)
        # Metal does not have two-argument atan(y, x); ensure only atan2(y, x) is used.
        self.assertIsNone(re.search(r'\batan\s*\(', metal))
        # Metal does not have cbrt(); ensure pow(..., 1.0f / 3.0f) is used.
        self.assertIsNone(re.search(r'\bcbrt\s*\(', metal))

    def test_home_and_overlay_wire_distortion_wave_on_shake_without_button(self):
        overlay = (ROOT / 'Sonivo/WaveShakeOverlayView.swift').read_text(encoding='utf-8')
        for token in [
            'struct DistortionWaveLensHostModifier: ViewModifier',
            'ShaderLibrary.distortionWaveLens(',
            'ShaderLibrary.distortionWaveBand(',
            'DistortionWaveParticle.makeParticles',
            'DistortionWaveSession.shared.activeEpoch',
            'maxSampleOffset: CGSize(width: 72, height: 72)',
        ]:
            self.assertIn(token, overlay)

        home = (ROOT / 'Sonivo/SonivoHomeRedesignedView.swift').read_text(encoding='utf-8')
        self.assertIn('.modifier(DistortionWaveLensHostModifier(isActive: showShakeOverlay))', home)
        self.assertIn('palette: waveColors', home)
        self.assertNotIn('GlassActionButton', home)

        model = (ROOT / 'Sonivo/DistortionWaveModel.swift').read_text(encoding='utf-8')
        for token in (
            'var aberration: Double = 0.0',
            'var strength: Double = 0.60',
            'var rimStrength: Double = 0.60',
            'var gatherGlow: Double = 0.0',
        ):
            self.assertIn(token, model)

    def test_native_ios26_liquid_glass_tab_bar_without_duplicate_dock(self):
        app = (ROOT / 'Sonivo/sonivoapp.swift').read_text(encoding='utf-8')
        self.assertIn('.tabBarMinimizeBehavior(.onScrollDown)', app)
        self.assertIn('.tabViewBottomAccessory {', app)
        for obsolete in ('LiquidGlassTabBar', '.toolbar(.hidden, for: .tabBar)', 'UITabBarAppearance'):
            self.assertNotIn(obsolete, app)
        self.assertFalse((ROOT / 'Sonivo/LiquidGlassTabBar.swift').exists())

    @unittest.skipUnless(
        platform.system() == 'Darwin' and shutil.which('swiftc'),
        'Runs native DistortionWaveModel Swift fixture on macOS',
    )
    def test_actual_swift_distortion_wave_timeline_and_particles(self):
        fixture = r'''
import Foundation
import CoreGraphics

@main struct Checks {
    static func main() {
        let style = DistortionWaveStyle.shakeDefault
        let origin = CGPoint(x: 196.5, y: 240)
        let f0 = DistortionWaveFront.evaluate(elapsed: 0.0, origin: origin, startRadius: 56, width: 393, height: 852, style: style)
        let fPre = DistortionWaveFront.evaluate(elapsed: 0.12, origin: origin, startRadius: 56, width: 393, height: 852, style: style)
        let fMid = DistortionWaveFront.evaluate(elapsed: 0.45, origin: origin, startRadius: 56, width: 393, height: 852, style: style)
        let fLate = DistortionWaveFront.evaluate(elapsed: 1.40, origin: origin, startRadius: 56, width: 393, height: 852, style: style)
        let fEnd = DistortionWaveFront.evaluate(elapsed: 2.60, origin: origin, startRadius: 56, width: 393, height: 852, style: style)

        precondition(!f0.launched && !fPre.launched, "Anticipation precedes launch")
        precondition(fPre.gravity > 0, "Anticipation must inhale screen inward")
        precondition(fPre.radius < f0.radius, "Radius inhales inward during anticipation")
        precondition(fMid.launched && fLate.launched, "Wave launches after anticipation")
        precondition(fMid.radius > 100 && fLate.radius > fMid.radius, "Wave radius expands monotonically after launch")
        precondition(fMid.energy > 0 && fMid.glow > 0, "Wave front carries lens energy and color glow mid-flight")
        precondition(fMid.rim > 0, "Rim activates as wave sweeps out")
        precondition(fEnd.energy == 0 && fEnd.glow == 0 && fEnd.rim == 0 && fEnd.gravity == 0, "All wave terms settle cleanly to 0 at end")

        let light = style.adapted(forLightSurface: true)
        precondition(light.strength < style.strength && light.blur < style.blur, "Light surface toning must soften wave")

        let particles = DistortionWaveParticle.makeParticles(style: style)
        precondition(particles.count == 89, "Expected 89 particles")
        for p in particles {
            let s1 = p.spot(front: fPre, startRadius: 56, style: style)
            let s2 = p.spot(front: fMid, startRadius: 56, style: style)
            let s3 = p.spot(front: fEnd, startRadius: 56, style: style)
            precondition(s1.x.isFinite && s1.y.isFinite && s1.alpha.isFinite)
            precondition(s2.x.isFinite && s2.y.isFinite && s2.alpha.isFinite)
            precondition(s3.alpha == 0, "All particles must fade out before end of wave")
        }
        print("DistortionWaveModel timeline, light toning, and 89 particles passed")
    }
}
'''
        with tempfile.TemporaryDirectory() as tmp:
            p = Path(tmp)
            (p / 'Checks.swift').write_text(fixture, encoding='utf-8')
            cmd = [
                'swiftc', '-swift-version', '6', '-parse-as-library',
                str(ROOT / 'Sonivo/DistortionWaveModel.swift'),
                str(p / 'Checks.swift'),
                '-o', str(p / 'checks'),
            ]
            build = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
            self.assertEqual(build.returncode, 0, build.stderr[-10000:])
            run = subprocess.run([str(p / 'checks')], capture_output=True, text=True, timeout=30)
            self.assertEqual(run.returncode, 0, (run.stdout + run.stderr)[-10000:])


if __name__ == '__main__':
    unittest.main()
