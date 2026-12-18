"""Contract tests for the Session-4 engines: every engine is compiled into the app target, reachable
from the UI, and Foundation-only (so Tests/test_engines_runtime.sh can compile it outside Xcode)."""
import re, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "YTDPocketViewer"
ENGINES = ["StudioPlatform", "YTDCore", "BlockResampler", "RPF7ArchiveEditor", "RPFTexturePipeline", "YTDMipOptimizer",
           "GTAResourceEngine", "PluginScriptAnalyzer", "ZipArchive", "AudioEngine", "OIVPackage", "UniversalModEngine"]

class EngineContract(unittest.TestCase):
    def test_engines_in_target_and_runtime_test(self):
        pbx = (ROOT / "YTDPocketViewer.xcodeproj" / "project.pbxproj").read_text()
        runner = (ROOT / "Tests" / "test_engines_runtime.sh").read_text()
        for e in ENGINES + ["ModAnalyzerView"]:
            self.assertEqual(pbx.count(f"{e}.swift in Sources"), 1, e)
        for e in ENGINES:
            self.assertIn(e, runner)

    def test_engines_are_foundation_only(self):
        for e in ENGINES:
            src = (SRC / f"{e}.swift").read_text()
            imports = set(re.findall(r"^import (\w+)", src, re.M))
            self.assertTrue(imports <= {"Foundation", "FoundationXML", "CryptoKit", "UIKit", "os", "Darwin"}, (e, imports))
            if "UIKit" in imports or "CryptoKit" in imports or "os" in imports:
                self.assertIn("#if canImport(", src, e)

    def test_ui_reaches_engines(self):
        app = (SRC / "YTDPocketViewerApp.swift").read_text()
        self.assertIn("ModAnalyzerView()", app)
        view = (SRC / "ModAnalyzerView.swift").read_text()
        for tok in ["UniversalModEngine.analyze(", "UniversalModEngine.optimize(", "SaveToFilesButton(", "ModDocumentPicker.present(", "ImportStager.stage(", "cancel.set()"]:
            self.assertIn(tok, view)
        self.assertIn("ProcessingSettingsSection()", (SRC / "StudioAppearance.swift").read_text())
        self.assertIn("UniversalModEngine.analyzeFile(", (SRC / "GenericAssetInspectorView.swift").read_text())

    def test_no_duplicate_data_readers(self):
        # Two Data.u16/u32 extensions with the same signature break the iOS build (found in Session 4).
        hits = [p.name for p in SRC.glob("*.swift") if re.search(r"func u32\(_ o: Int\)", p.read_text())
                and "extension Data" in p.read_text()]
        self.assertEqual(hits, ["YTDCore.swift"])

    def test_analyzer_uses_copying_picker_not_file_importer(self):
        self.assertNotIn(".fileImporter(", (SRC / "ModAnalyzerView.swift").read_text())

    def test_oiv_never_executes(self):
        src = (SRC / "OIVPackage.swift").read_text()
        for bad in ["Process(", "NSTask", "system(", "posix_spawn"]:
            self.assertNotIn(bad, src)

    def test_export_builder_uses_streaming_zip_writer(self):
        src = (SRC / "ModOptimizerView.swift").read_text()
        builder = src[src.index("enum ModExportBuilder {"):src.index("// MARK: History")]
        self.assertIn("ZipArchiveWriter(creating: zip)", builder)
        self.assertIn("writer.add(path: relative, file: file", builder)
        self.assertIn("ZipArchiveReader(url: completed)", builder)
        self.assertNotIn("zipItem(at:", builder)
        self.assertIn("return only", builder)

    def test_zip_file_writer_uses_bounded_adaptive_chunks(self):
        src = (SRC / "ZipArchive.swift").read_text()
        self.assertIn("StudioMemory.maxInMemoryResourceBytes", src)
        self.assertIn("StudioMemory.ioChunkBytes", src)
        self.assertIn("streamFrom: h", src)

    def test_legacy_optimizer_checks_headroom_and_memory_warnings(self):
        src = (SRC / "ModOptimizerView.swift").read_text()
        self.assertIn('requireHeadroom(for: "starting mod optimization")', src)
        self.assertIn("UIApplication.didReceiveMemoryWarningNotification", src)
        self.assertIn("model.cancelRun()", src)

    def test_blood_fx_warnings_cannot_be_reported_as_passed(self):
        src = (SRC / "ModIntelligence.swift").read_text()
        self.assertIn("$0.status == .fail || $0.status == .warning", src)
        self.assertIn("Ground splatter / decal textures", src)
        self.assertIn("Body wound textures", src)
        self.assertIn("External game-effect references", src)

    def test_memory_warnings_stop_active_jobs_at_safe_checkpoints(self):
        for name in ["ModAnalyzerView.swift", "BlackPortView.swift"]:
            src = (SRC / name).read_text()
            self.assertIn("UIApplication.didReceiveMemoryWarningNotification", src)
            self.assertIn("cancel.set()", src)
            self.assertIn("next safe checkpoint", src)

    def test_black_port_budget_accounts_for_bc_decode_halving(self):
        src = (SRC / "BlackPortRuntime.swift").read_text()
        self.assertIn("gpuReadsBC ? textures : textures / 2", src)
        self.assertIn("var textureHeadroomMB: Int { engineVideoMemoryMB }", src)
        self.assertIn("YTD Studio's own process headroom is deliberately NOT used", src)
        self.assertIn("not free memory", (SRC / "BlackPortView.swift").read_text())

    def test_staged_imports_are_content_addressed(self):
        src = (SRC / "ModImportManager.swift").read_text()
        stage = src[src.index("enum ImportStager {"):src.index("// MARK: -", src.index("enum ImportStager {") + 1)]
        self.assertIn("StudioHash.sha256Hex(of: readable)", stage)
        self.assertIn("appendingPathComponent(digest", stage)
        self.assertIn("StudioHash.sha256Hex(of: target)", stage)

    def test_memory_reserve_is_device_adaptive(self):
        src = (SRC / "StudioPlatform.swift").read_text()
        self.assertIn("os_proc_available_memory()", src)
        self.assertIn("mach_task_basic_info()", src)
        self.assertIn("sampledPeakResidentBytes", src)
        self.assertIn("physicalBytes / 16", src)
        # Per-resource limit: physical-RAM based, narrowed by live iOS headroom (never a fixed 64 MiB cap that
        # refuses valid resources); the reserve follows the user-adjustable MemoryPolicy headroom.
        self.assertIn("max(16 << 20, Int(min(available / 7, UInt64(Int.max))))", src)
        self.assertIn("MemoryPolicy.current().headroom(limit: limit)", src)
        self.assertIn("safetyReserveBytes", src)
        self.assertNotIn("defaultSafetyReserveBytes", src)

if __name__ == "__main__":
    unittest.main()
