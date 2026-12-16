import re, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "YTDPocketViewer"
NEW = ["ModImportManager.swift", "ModOptimizerCore.swift", "ModOptimizerView.swift"]
read = lambda n: (SRC / n).read_text(encoding="utf-8")

def balanced(text):
    # strip strings/comments crudely, then check bracket balance
    text = re.sub(r'//.*', '', text)
    text = re.sub(r'"(?:\\.|[^"\\\n])*"', '""', text)
    stack, pairs = [], {')': '(', ']': '[', '}': '{'}
    for ch in text:
        if ch in '([{': stack.append(ch)
        elif ch in ')]}':
            if not stack or stack.pop() != pairs[ch]: return False
    return not stack

class PickerContract(unittest.TestCase):
    def test_uses_native_uikit_picker_with_system_types_only(self):
        t = read("ModImportManager.swift")
        # Milestone 22: files are copied into the app sandbox by the system (asCopy: true);
        # only the separate folder picker stays in place (iOS cannot copy folders).
        self.assertIn("UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)", t)
        self.assertIn("UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)", t)
        self.assertIn("allowsMultipleSelection = multiple", t)
        self.assertNotIn("gtaYTD", t)  # no unregistered custom UTType (LiveContainer-safe)

    def test_security_scope_and_coordination(self):
        t = read("ModImportManager.swift")
        self.assertIn("startAccessingSecurityScopedResource", t)
        self.assertIn("stopAccessingSecurityScopedResource", t)
        self.assertIn("NSFileCoordinator", t)

    def test_no_silent_failure_paths(self):
        t = read("ModImportManager.swift")
        self.assertIn("outcome.errors.append", t)
        self.assertIn("copy verification failed", t)

    def test_home_buttons_use_presenter_and_no_dead_importer_calls(self):
        t = read("YTDPocketViewerApp.swift")
        self.assertNotIn("showImporter = true", t)
        self.assertIn("presentFilePicker()", t)
        self.assertIn("ModOptimizerView()", t)
        self.assertEqual(len(re.findall(r"\.fileImporter\(", t)), 1)

class ProjectRegistration(unittest.TestCase):
    def test_files_registered_everywhere(self):
        pbx = (ROOT / "YTDPocketViewer.xcodeproj" / "project.pbxproj").read_text()
        for name in NEW:
            self.assertGreaterEqual(pbx.count(name), 4, name)  # file ref x2, build file x2
            self.assertTrue((SRC / name).exists())

class SourceHygiene(unittest.TestCase):
    def test_brackets_balanced(self):
        for name in NEW + ["YTDPocketViewerApp.swift"]:
            self.assertTrue(balanced(read(name)), name)

    def test_no_placeholder_or_fabricated_numbers(self):
        for name in NEW:
            t = read(name)
            for bad in ("TODO", "FIXME", "placeholder", "fake", "simulate"):
                self.assertNotIn(bad, t.lower() if bad.islower() else t, f"{bad} in {name}")
            self.assertNotIn("estimatedSavings", t)

class EnginePolicy(unittest.TestCase):
    def test_scripts_and_text_never_rewritten(self):
        t = read("ModOptimizerCore.swift")
        for ext in ('"asi", "dll", "ysc"', '"xml", "meta"'):
            self.assertIn(ext, t)
        # scripts/config categories must fall to PlannedAction.none (the default) - no action assigned in those cases
        block = t[t.index('case "asi"'):t.index('case "ydr"')]
        self.assertNotIn("rec.action =", block)

    def test_outputs_validated_before_reported_optimized(self):
        t = read("ModOptimizerCore.swift")
        self.assertIn("YTDDocument.open(url: target, data: reread)", t)
        self.assertIn("Alpha channel would be lost", t)
        self.assertIn("Original preserved.", t)

    def test_originals_separate_from_output(self):
        t = read("ModOptimizerCore.swift") + read("ModImportManager.swift")
        self.assertIn('"original"', t); self.assertIn('"optimized"', t)

    def test_intensity_levels_drive_engine(self):
        t = read("ModOptimizerCore.swift")
        for use in ("settings.textureMaxEdge", "settings.intensity.maxImageEdge", "settings.intensity.jpegQuality"):
            self.assertIn(use, t)

if __name__ == "__main__":
    unittest.main()
