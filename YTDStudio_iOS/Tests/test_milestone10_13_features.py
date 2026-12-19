from pathlib import Path
import re
import unittest

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "YTDPocketViewer"
PROJECT = ROOT / "YTDPocketViewer.xcodeproj" / "project.pbxproj"

class ExpandedWorkshopContractTests(unittest.TestCase):
    def test_new_swift_sources_are_in_xcode_target(self):
        project = PROJECT.read_text()
        for name in ["TextureDDSDecoder.swift", "MetadataResourceEditorView.swift", "ModelWorkshopView.swift", "ModProjectWorkspaceView.swift", "RPF7ArchiveReader.swift", "RPF7ArchiveWriter.swift"]:
            with self.subTest(name=name):
                self.assertTrue((APP / name).exists())
                self.assertIn(name, project)
                self.assertIn(f"{name} in Sources", project)

    def test_dds_decoder_has_real_bc_decoders_and_bounds(self):
        source = (APP / "TextureDDSDecoder.swift").read_text()
        for token in ['case "DXT1"', 'case "DXT3"', 'case "DXT5"', 'case "ATI1"', 'case "ATI2"', "decodeBC", "width * height <= 64_000_000", "truncatedData"]:
            self.assertIn(token, source)

    def test_metadata_editor_validates_before_atomic_write_and_backup(self):
        source = (APP / "MetadataResourceEditorView.swift").read_text()
        self.assertIn("JSONSerialization.jsonObject", source)
        self.assertIn("XMLParser(data:", source)
        self.assertIn("options: .atomic", source)
        self.assertIn(".ytdstudio.bak", source)

    def test_model_workshop_is_interchange_only_and_exports_obj(self):
        source = (APP / "ModelWorkshopView.swift").read_text()
        for token in ["import SceneKit", "import ModelIO", "allowsCameraControl = true", "exportOBJ()", '"f \\(idx[i]', "GTA RSC7 resources"]:
            self.assertIn(token, source)

    def test_rpf_writer_creates_open_archives_and_is_registered(self):
        source = (APP / "RPF7ArchiveWriter.swift").read_text()
        self.assertIn("RPF7ArchiveWriter.write(files: files, to: output)", (APP / "ModProjectWorkspaceView.swift").read_text())
        self.assertIn("0x4E45_504F", source)
        self.assertIn("dataOffsetBlocks | 0x80_0000", source)
        self.assertIn("stagingURL", source)

    def test_mod_project_preserves_originals_and_hashes_working_assets(self):
        source = (APP / "ModProjectWorkspaceView.swift").read_text()
        for token in ["Originals/", "Working/", "SHA256()", "Restore original", "project.json", "options: .atomic"]:
            self.assertIn(token, source)

if __name__ == "__main__":
    unittest.main()
