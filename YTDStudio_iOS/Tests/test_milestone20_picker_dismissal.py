import unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "YTDPocketViewer"

class PickerDismissalContract(unittest.TestCase):
    def test_results_delivered_after_dismissal(self):
        t = (SRC / "ModImportManager.swift").read_text()
        self.assertIn("private func deliver(", t)
        self.assertIn("asyncAfter", t)
        self.assertNotIn("didPickDocumentsAt urls: [URL]) { done(urls) }", t)
        self.assertNotIn("documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { done([]) }", t)

if __name__ == "__main__":
    unittest.main()

class ViewerContract(unittest.TestCase):
    def setUp(self):
        self.t = (SRC / "ModelWorkshopView.swift").read_text()

    def test_viewer_controls_present(self):
        for token in ["fillMode", ".lines", "YTD_KEY", "YTD_AMBIENT", "collectMaterials()", "frameCamera()", "dimensionsText", "fileSizeText", "asset.loadTextures()"]:
            self.assertIn(token, self.t)

    def test_unsupported_formats_are_reported_not_faked(self):
        for token in ['"ydr", "ydd", "yft", "ybn"', 'case "fbx"', 'case "gltf", "glb"', "no drawable/fragment/collision parser"]:
            self.assertIn(token, self.t)

    def test_workshop_uses_native_picker_not_fileimporter(self):
        self.assertNotIn(".fileImporter(", self.t)
        self.assertIn("ModDocumentPicker.present", self.t)
