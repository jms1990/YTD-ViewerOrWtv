from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]
SRC = (ROOT / "YTDPocketViewer" / "ModSlimmerView.swift").read_text()

class Milestone17Tests(unittest.TestCase):
    def test_registered_in_project(self):
        p = (ROOT / "YTDPocketViewer.xcodeproj" / "project.pbxproj").read_text()
        self.assertIn("ModSlimmerView.swift in Sources", p)
        self.assertEqual(p.count("A10000000000000000000022"), 2)
        self.assertEqual(p.count("B10000000000000000000022"), 3)

    def test_reachable_from_archive_workspace(self):
        s = (ROOT / "YTDPocketViewer" / "ImportedFileWorkspaceView.swift").read_text()
        self.assertIn("ModSlimmerView(sourceURL: stagedURL)", s)

    def test_safety_and_verification_present(self):
        for token in ["isSafe(", "isDataEncrypted", "autoreleasepool", "YTDDocument.open", "Output verification failed",
                      "assembly.xml", "expectedFileCount", ".noOverwrite"]:
            self.assertIn(token, SRC)

    def test_source_never_modified(self):
        self.assertNotIn("removeItem(at: source", SRC)
        self.assertNotIn("write(to: source", SRC)

    def test_does_not_claim_memory_or_rpf_support(self):
        self.assertIn("In-game memory use is not reduced", SRC)
        self.assertIn("RPF7 archives", SRC)

class Milestone17OIVManifestTests(unittest.TestCase):
    def test_manifest_sources_are_verified(self):
        for token in ["enum OIVManifest", 'attributeDict["source"]', "OIV check failed", "missingBefore", "shouldResolveExternalEntities = false"]:
            self.assertIn(token, SRC)

    def test_backslash_sources_are_normalized(self):
        self.assertIn('replacingOccurrences(of: "\\\\", with: "/")', SRC)

class Milestone17LosslessTests(unittest.TestCase):
    def test_c_helpers_declared_and_defined(self):
        h = (ROOT / "YTDPocketViewer" / "YTDInflater.h").read_text()
        c = (ROOT / "YTDPocketViewer" / "YTDInflater.c").read_text()
        for name in ["ytd_inflate_raw_ex", "ytd_deflate_raw_best"]:
            self.assertIn(name, h); self.assertIn(name, c)

    def test_recompressor_has_all_three_gates(self):
        # RSC7Recompressor moved to the Foundation-only GTAResourceEngine.swift (shared with UniversalModEngine).
        engine = (ROOT / "YTDPocketViewer" / "GTAResourceEngine.swift").read_text()
        self.assertIn("enum RSC7Recompressor", engine)
        self.assertNotIn("enum RSC7Recompressor", SRC)
        for token in ["used == payload.count", "check == plain", "out.count < file.count"]:
            self.assertIn(token, engine)

    def test_detection_by_signature_not_extension(self):
        self.assertIn("hasRSC7Magic", SRC)

if __name__ == "__main__":
    unittest.main()
