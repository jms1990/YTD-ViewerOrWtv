from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]

class Milestone14Tests(unittest.TestCase):
    def test_character_sample_pack_contains_exact_supplied_resources(self):
        folder = ROOT / "SampleFiles" / "Michael_De_Santa_Character"
        expected = {"michael_de_santa.ybn", "michael_de_santa.ydr", "michael_de_santa.ytd", "michael_de_santa.ytyp"}
        self.assertEqual({p.name for p in folder.iterdir()}, expected)
        for path in folder.iterdir():
            data = path.read_bytes()
            self.assertGreater(len(data), 16)
            self.assertEqual(data[:4], b"RSC7")

    def test_appearance_settings_have_persistent_user_controls(self):
        source = (ROOT / "YTDPocketViewer" / "StudioAppearance.swift").read_text()
        for token in ["accentHex", "backgroundHex", "surfaceHex", "textHex", "fontScale", "cornerRadius", "spacing", "layoutStyle", "reduceMotion", "haptics", "UserDefaults"]:
            self.assertIn(token, source)
        self.assertIn("AppearanceSettingsView", source)
        self.assertIn("ColorPicker", source)

    def test_project_registers_settings_and_bundled_sample_folder(self):
        project = (ROOT / "YTDPocketViewer.xcodeproj" / "project.pbxproj").read_text()
        self.assertIn("StudioAppearance.swift in Sources", project)
        self.assertIn("Michael_De_Santa_Character in Resources", project)
        app = (ROOT / "YTDPocketViewer" / "YTDPocketViewerApp.swift").read_text()
        self.assertIn("CharacterSamplePackView", app)
        self.assertIn("AppearanceSettingsView", app)

if __name__ == "__main__":
    unittest.main()
