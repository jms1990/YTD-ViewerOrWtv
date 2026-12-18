import re, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "YTDPocketViewer"
read = lambda n: (SRC / n).read_text(encoding="utf-8")


def balanced(text):
    text = re.sub(r"//.*", "", text)
    text = re.sub(r'"(?:\\.|[^"\\\n])*"', '""', text)
    stack, pairs = [], {")": "(", "]": "[", "}": "{"}
    for ch in text:
        if ch in "([{": stack.append(ch)
        elif ch in ")]}":
            if not stack or stack.pop() != pairs[ch]: return False
    return not stack


class ImportContract(unittest.TestCase):
    """STATIC checks only (no Swift toolchain here). They pin the import design; they do not execute it."""

    def setUp(self):
        self.mgr = read("ModImportManager.swift")
        self.app = read("YTDPocketViewerApp.swift")

    def test_file_picker_copies_into_app_before_delegate(self):
        self.assertIn("forOpeningContentTypes: [.item], asCopy: true", self.mgr)

    def test_folder_picker_is_separate_and_in_place(self):
        self.assertIn("forOpeningContentTypes: [.folder], asCopy: false", self.mgr)
        self.assertIn("func pickFolder()", self.mgr)
        self.assertIn("imp.pickFolder()", read("ModOptimizerView.swift"))

    def test_home_screen_stages_before_routing_and_reports_errors(self):
        self.assertIn("private func stageAndRoute(_ source: URL)", self.app)
        self.assertIn("ImportStager.stage(source, retain: false)", self.app)
        body = self.app[self.app.index("private func stageAndRoute"):]
        body = body[:body.index("var body: some View")]
        self.assertIn("errorMessage = error.localizedDescription", body)
        self.assertIn("isImporting = false", body)
        # every entry point goes through staging: picker, .fileImporter, onOpenURL
        for needle in ["if let url = urls.first { stageAndRoute(url) }", "stageAndRoute(source)"]:
            self.assertIn(needle, self.app)
        self.assertNotIn("private func openExternalFile(_ source: URL) {\n        routeImportedFile(source)", self.app)

    def test_stager_scopes_coordinates_copies_and_verifies(self):
        for needle in ["startAccessingSecurityScopedResource", "NSFileCoordinator", "copyItem",
                       "Copy verification failed", "is empty or its size could not be read", "purgeStale"]:
            self.assertIn(needle, self.mgr)

    def test_picker_temp_copies_cleaned_but_user_files_never_deleted(self):
        self.assertIn("isInsideTemporaryDirectory(picked)", self.mgr)
        self.assertNotIn("removeItem(at: source)\n        return target", self.mgr)  # staging never deletes a non-tmp original


class ExportContract(unittest.TestCase):
    def setUp(self):
        self.mgr = read("ModImportManager.swift")
        self.view = read("ModOptimizerView.swift")
        self.app = read("YTDPocketViewerApp.swift")

    def test_native_save_to_files_exporter(self):
        self.assertIn("UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)", self.mgr)
        self.assertIn("struct SaveToFilesButton", self.mgr)

    def test_success_only_after_ios_confirms_save(self):
        self.assertIn("deliver(.success(saved))", self.mgr)
        self.assertIn("deliver(.success(nil))", self.mgr)  # cancel is NOT reported as success
        # "Saved" is shown only after the destination was read back and its size matched.
        self.assertIn("switch ExportPipeline.verify(saved: saved, expected: toPresent)", self.mgr)
        self.assertIn("size checked", self.mgr)

    def test_refuses_empty_or_missing_files(self):
        for needle in ["the optimized data is empty", "The file to export is empty", "no longer exists",
                       "The export file is missing or empty", "The ZIP was created empty", "ZIP verification failed"]:
            self.assertIn(needle, self.mgr + self.view)

    def test_optimizer_exports_optimized_output_not_originals(self):
        self.assertIn("ModProjectStore.optimizedRoot(for: importer.projectID)", self.view)
        build = self.view[self.view.index("func buildExport()"):self.view.index("func newProject()")]
        self.assertNotIn("originalRoot", build)

    def test_single_output_keeps_name_and_extension(self):
        self.assertIn("if files.count == 1, let only = files.first", self.view)
        self.assertIn("ModDocumentExporter.fileSize(only) > 0", self.view)
        self.assertIn("return only", self.view)

    def test_results_screen_offers_save_and_share(self):
        self.assertIn('SaveToFilesButton(title: "Save to Files…"', self.view)
        self.assertIn("ShareLink(item: url)", self.view)

    def test_standalone_ytd_exports_offer_save_to_files(self):
        self.assertEqual(self.app.count("SaveToFilesButton("), 2)
        self.assertIn('"_optimized.ytd"', self.app)
        self.assertIn("source: .data(result.data)", self.app)


class RegressionGuards(unittest.TestCase):
    ENGINE = ["ModOptimizerCore.swift", "YTDMipOptimizer.swift", "YTDInflater.c", "TextureDDSDecoder.swift",
              "RPF7ArchiveWriter.swift", "RPF7ArchiveReader.swift"]

    def test_engine_files_untouched_by_milestone22(self):
        # Milestone 22 must not edit the optimizer/engine. The pre-existing marker proves they are the M21 files.
        for name in self.ENGINE:
            self.assertTrue((SRC / name).exists(), name)
        self.assertIn("enum ModOptimizerEngine", read("ModOptimizerCore.swift"))
        self.assertNotIn("ImportStager", read("ModOptimizerCore.swift"))
        self.assertNotIn("SaveToFilesButton", read("YTDMipOptimizer.swift"))

    def test_no_new_files_needed_in_xcodeproj(self):
        pbx = (ROOT / "YTDPocketViewer.xcodeproj" / "project.pbxproj").read_text()
        for name in ["ModImportManager.swift", "ModOptimizerView.swift", "YTDPocketViewerApp.swift"]:
            self.assertGreaterEqual(pbx.count(name), 4, name)

    def test_brackets_balanced(self):
        for name in ["ModImportManager.swift", "ModOptimizerView.swift", "YTDPocketViewerApp.swift", "ModelWorkshopView.swift"]:
            self.assertTrue(balanced(read(name)), name)

    def test_no_stale_allowFolders_callers(self):
        for p in SRC.glob("*.swift"):
            self.assertNotIn("allowFolders:", p.read_text(encoding="utf-8"), p.name)


class TestFixtures(unittest.TestCase):
    def test_device_test_zip_is_valid_and_nonempty(self):
        import zipfile
        z = ROOT / "SampleFiles" / "YTD_Studio_Import_Test.zip"
        self.assertTrue(z.exists())
        with zipfile.ZipFile(z) as zf:
            self.assertIsNone(zf.testzip())
            names = zf.namelist()
            self.assertIn("04_a_sext_stripperinfernus.ytd", names)
            self.assertTrue(all(zf.getinfo(n).file_size > 0 for n in names))


class RemainingPathsContract(unittest.TestCase):
    def test_every_optimized_output_export_offers_save_to_files(self):
        for name in ["ModSlimmerView.swift", "ImportedFileWorkspaceView.swift", "TextureOptimizationView.swift",
                     "ModOptimizerView.swift", "YTDPocketViewerApp.swift"]:
            self.assertIn("SaveToFilesButton(", read(name), name)

    def test_mod_projects_import_no_longer_uses_in_place_file_importer(self):
        t = read("ModProjectWorkspaceView.swift")
        self.assertNotIn(".fileImporter(", t)
        self.assertIn("ModDocumentPicker.present(multiple: true)", t)
        self.assertTrue(balanced(t))

    def test_only_remaining_file_importer_is_home_image_replacement(self):
        hits = [p.name for p in SRC.glob("*.swift") if ".fileImporter(" in p.read_text(encoding="utf-8")]
        self.assertEqual(hits, ["YTDPocketViewerApp.swift"])


if __name__ == "__main__":
    unittest.main()
