import re, unittest
from pathlib import Path

SRC = Path(__file__).resolve().parents[1] / "YTDPocketViewer" / "YTDPocketViewerApp.swift"

class ImportPickerRegression(unittest.TestCase):
    """SwiftUI only reliably presents the last .fileImporter on a view; the home screen once had two."""
    def test_home_screen_has_single_file_importer(self):
        self.assertEqual(len(re.findall(r"\.fileImporter\(", SRC.read_text(encoding="utf-8"))), 1)

    def test_single_importer_routes_both_purposes(self):
        text = SRC.read_text(encoding="utf-8")
        self.assertIn("openFile(result)", text)
        self.assertIn("prepareReplacement(result)", text)
        self.assertIn("case .image", text)

if __name__ == "__main__":
    unittest.main()
