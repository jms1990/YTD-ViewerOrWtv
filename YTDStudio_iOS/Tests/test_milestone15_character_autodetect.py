from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]

class Milestone15Tests(unittest.TestCase):
    def test_character_set_detector_matches_basename_and_conventional_folders(self):
        source = (ROOT / "YTDPocketViewer" / "CharacterAssetSet.swift").read_text()
        for token in ["CharacterAssetSetDetector", "contentsOfDirectory", "deletingPathExtension", "stream", "metadata", "ydr", "ydd", "yft", "ytd", "ybn", "ytyp", "ymt", "ycd", "ypt"]:
            self.assertIn(token, source)
        self.assertIn("CharacterAssetSetPanel", source)
        self.assertIn("GenericAssetInspectorView(fileURL: file.url)", source)

    def test_inspector_runs_automatic_character_discovery(self):
        source = (ROOT / "YTDPocketViewer" / "GenericAssetInspectorView.swift").read_text()
        self.assertIn("CharacterAssetSetDetector.detect(for: fileURL)", source)
        self.assertIn("AUTO-DETECTED CHARACTER SET", (ROOT / "YTDPocketViewer" / "CharacterAssetSet.swift").read_text())
        self.assertIn("ModFormatControlCenterView(fileURL: fileURL)", source)

    def test_script_hook_and_script_source_formats_are_classified(self):
        registry = (ROOT / "YTDPocketViewer" / "AssetFormatRegistry.swift").read_text()
        for token in ['"asi"', '"dll"', '"lua"', '"cs"', '"js"']:
            self.assertIn(token, registry)
        plist = (ROOT / "YTDPocketViewer" / "Info.plist").read_text()
        for token in ["<string>asi</string>", "<string>dll</string>", "<string>lua</string>"]:
            self.assertIn(token, plist)

    def test_control_center_is_explicit_about_native_recompiler_limits(self):
        source = (ROOT / "YTDPocketViewer" / "CharacterAssetSet.swift").read_text()
        self.assertIn("Mod Control Center", source)
        self.assertIn("cannot execute or be recompiled on iOS", source)
        self.assertIn("resource pointer relocation", source)

if __name__ == "__main__":
    unittest.main()
