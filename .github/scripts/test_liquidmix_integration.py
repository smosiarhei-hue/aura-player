"""Integration and contract checks for LiquidMix ONNX AutoMix engine."""

from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "Packages" / "LiquidMix"


class LiquidMixIntegrationTests(unittest.TestCase):
    def test_package_manifest_and_c_bridge_isolation(self):
        pkg_swift = (PKG / "Package.swift").read_text(encoding="utf-8")
        self.assertIn('.binaryTarget(', pkg_swift)
        self.assertIn('name: "onnxruntime"', pkg_swift)
        self.assertIn('name: "LiquidMixOrtC"', pkg_swift)
        self.assertIn('name: "LiquidMix"', pkg_swift)
        self.assertIn('.swiftLanguageMode(.v6)', pkg_swift)

        header = (PKG / "Sources" / "LiquidMixOrtC" / "include" / "LiquidMixOrtBridge.h").read_text(encoding="utf-8")
        self.assertNotIn("onnxruntime_c_api.h", header)
        self.assertIn("lmx_ort_session_create", header)
        self.assertIn("lmx_ort_session_run", header)

        c_impl = (PKG / "Sources" / "LiquidMixOrtC" / "LiquidMixOrtBridge.c").read_text(encoding="utf-8")
        self.assertIn("onnxruntime_c_api.h", c_impl)
        self.assertIn("DisableCpuMemArena", c_impl)
        self.assertIn("COREML_FLAG_ENABLE_ON_SUBGRAPH", c_impl)

    def test_selected_highest_accuracy_models_and_release_delivery(self):
        models_spec = (PKG / "Sources" / "LiquidMix" / "LiquidMixModels.swift").read_text(encoding="utf-8")
        store = (PKG / "Sources" / "LiquidMix" / "LiquidMixModelStore.swift").read_text(encoding="utf-8")
        for model in (
            "liquidmixnet_v4.onnx",
            "liquidmixnet_v4_mixer.onnx",
            "Kim_Vocal_2.onnx",
            "beat_this_final0_q8.onnx",
        ):
            self.assertIn(model, models_spec)
        self.assertIn("liquidmix-models-v4", models_spec)
        self.assertNotIn("liquidmixnet_v3", models_spec)
        self.assertNotIn("liquidmix-models-v3", models_spec)
        self.assertIn("SHA256", store)
        self.assertIn("600", store)
        self.assertNotIn("vocals_umxhq_int8", models_spec + store)

    def test_dynamic_phrase_bars_and_dsp_pipeline(self):
        encoder = (PKG / "Sources" / "LiquidMix" / "LiquidMixEncoderEngine.swift").read_text(encoding="utf-8")
        self.assertIn("phrase_bars_logits", encoder)
        self.assertIn("selectDiverseStyle", encoder)
        self.assertIn("shapeDjMixerCurves", encoder)

        renderer = (PKG / "Sources" / "LiquidMix" / "LiquidMixTransitionRenderer.swift").read_text(encoding="utf-8")
        self.assertIn("WsolaTimeStretch", renderer)
        self.assertIn("DeckBassCrossover", renderer)
        self.assertIn("StereoPeakHoldLimiter", renderer)
        self.assertIn("MdxNetStemSeparator.shared.separateVocalAndInstrumentalStems", renderer)
        self.assertIn("let rollEnd = min(max(dropT, 0.25), 0.78)", renderer)
        self.assertIn("let rollStart = max(0.14, rollEnd - 0.25)", renderer)
        self.assertIn("enableStemSeparation: Bool = true", renderer)

        mdx = (PKG / "Sources" / "LiquidMix" / "MdxNetStemSeparator.swift").read_text(encoding="utf-8")
        self.assertIn("vDSP_fft_zipD", mdx)
        self.assertIn("activeProcessorCount / 2", mdx)

        dsp = (PKG / "Sources" / "LiquidMix" / "LiquidMixDSP.swift").read_text(encoding="utf-8")
        self.assertIn("anaPos / Double(sr)", dsp)

        planner = (PKG / "Sources" / "LiquidMix" / "LiquidMixBaselinePlanner.swift").read_text(encoding="utf-8")
        for unusual in (".quickDropCut", ".tapeStopDrop", ".rhythmicBeatGate", ".mashupReverseOverBeat", ".mashupStemBridge"):
            self.assertIn(unusual, planner)

        dsp_tests = (ROOT / "Tests" / "UnitTests" / "LiquidMixDSPTests.swift").read_text(encoding="utf-8")
        self.assertNotIn(".eqFilterCrossfade", dsp_tests)

    def test_player_wiring_and_legacy_retirement(self):
        proj = (ROOT / "project.yml").read_text(encoding="utf-8")
        self.assertIn("Packages/LiquidMix", proj)
        self.assertNotIn("AutoMixV2", proj)
        self.assertNotIn("NeuroMix", proj)
        self.assertFalse((ROOT / "Packages" / "AutoMixV2").exists())
        self.assertFalse((ROOT / "Packages" / "NeuroMix").exists())

        core = (ROOT / "Sonivo" / "playercore.swift").read_text(encoding="utf-8")
        self.assertIn("import LiquidMix", core)
        self.assertIn("LiquidMixRuntime.shared", core)
        self.assertIn("landLiquidMixOntoDryB", core)
        for forbidden in ("import AudioEngineCore", "import MixPlanner", "import NeuroMixEngine", "HTDemucs", "MidSideStemBaker"):
            self.assertNotIn(forbidden, core)

        manual_next = core.split("func next() {", 1)[1].split("func previous()", 1)[0]
        self.assertNotIn("scheduleSimpleTransition(", manual_next)
        self.assertNotIn("isLiquidMixTransitionMode", manual_next)
        self.assertIn("cancelTransition()", manual_next)

        runtime = (ROOT / "Sonivo" / "LiquidMixRuntime.swift").read_text(encoding="utf-8")
        self.assertIn("LiquidMixEncoderEngine.shared.refine", runtime)
        self.assertIn("LiquidMixTransitionRenderer.render", runtime)
        self.assertIn("predecodedOutgoing", runtime)
        self.assertIn("failedPrepKey", runtime)
        self.assertIn("schedulePrepRetry", runtime)
        self.assertIn("enableStemSeparation", runtime)

        diagnostics = (ROOT / "Sonivo" / "LiquidMixDiagnosticsView.swift").read_text(encoding="utf-8")
        self.assertIn("if !snap.allReady", diagnostics)

        self.assertIn("LiquidMixRuntime.shared.ensureModelsDownloadedIfNeeded(userInitiated: false)", core)
        self.assertIn("LiquidMixAudioDecoder.openPlaybackSource(localURL)", core)
        settings = (ROOT / "Sonivo" / "settingsview.swift").read_text(encoding="utf-8")
        self.assertIn("automixStatusRow(for: snap)", settings)

        models = (ROOT / "Sonivo" / "models.swift").read_text(encoding="utf-8")
        self.assertNotIn("case duet", models)


if __name__ == "__main__":
    unittest.main()
