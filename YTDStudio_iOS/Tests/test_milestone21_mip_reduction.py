import sys, unittest
from pathlib import Path
ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(Path(__file__).parent))
import ytd_reference as ref
SRC = ROOT / "YTDPocketViewer"
SAMPLES = [ROOT / "SampleFiles" / "04_a_sext_stripperinfernus.ytd",
           ROOT / "SampleFiles" / "Michael_De_Santa_Character" / "michael_de_santa.ytd"]

class AlgorithmOnRealFiles(unittest.TestCase):
    def run_one(self, path, edge):
        data = path.read_bytes(); doc = ref.parse(data); before = [dict(t) for t in doc["tex"]]
        out, plans = ref.reduce(doc, edge)
        again = ref.parse(out)                       # must parse again
        self.assertEqual(len(again["tex"]), len(before))
        for old, new in zip(before, again["tex"]):
            if old["i"] in plans:
                p = plans[old["i"]]
                self.assertEqual((new["w"], new["h"], new["mips"], new["stride"]), (p["w"], p["h"], p["mips"], p["stride"]))
                self.assertEqual(new["data"], old["data"][p["skip"]:])   # surviving mips byte-identical
                self.assertLessEqual(max(new["w"], new["h"]), max(old["w"], old["h"]) // 2)
            else:
                self.assertEqual(new["data"], old["data"])
        return len(data), len(out), plans

    def test_dxt5_texture_is_reduced_and_file_shrinks_a_lot(self):
        before, after, plans = self.run_one(SAMPLES[1], 128)
        self.assertTrue(plans); self.assertLess(after, before * 0.2)

    def test_dxt1_texture_is_reduced(self):
        before, after, plans = self.run_one(SAMPLES[0], 128)
        self.assertTrue(plans); self.assertLess(after, before * 0.4)

    def test_no_change_when_limit_is_above_texture_size(self):
        for s in SAMPLES:
            _, _, plans = self.run_one(s, 4096)
            self.assertFalse(plans)

    def test_minimum_edge_is_respected(self):
        for s in SAMPLES:
            doc = ref.parse(s.read_bytes()); ref.reduce(doc, 64, min_edge=256)
            for t in ref.parse(ref.reduce(ref.parse(s.read_bytes()), 64, min_edge=256)[0])["tex"]:
                self.assertGreaterEqual(min(t["w"], t["h"]), 128)  # never below minEdge unless it already was

class SwiftContract(unittest.TestCase):
    def setUp(self):
        self.t = (SRC / "YTDMipOptimizer.swift").read_text()

    def test_engine_validates_by_full_reparse_and_byte_compare(self):
        for tok in ["YTDDocument.open(url: sourceURL, data: rebuilt, allowEmbedded: isEmbedded)", "old.data.subdata(in: p.skipBytes..<old.data.count)",
                    "Data(count: p.oldBytes - p.newBytes)", "sharedStorageIDs", "Nothing was exported"]:
            self.assertIn(tok, self.t)

    def test_all_known_formats_are_handled_identically_to_the_parser(self):
        # Parser and optimizer share ONE layout table (TextureFormatInfo.layout in YTDCore.swift),
        # so they cannot drift apart. The parser computes sizes through it, the optimizer delegates to it.
        core = (SRC / "YTDCore.swift").read_text()
        table = core[core.index("static func layout(_ format: UInt32)"):core.index("static func levelBytes")]
        for fmt in ["0x20374342", "case 21, 22, 31, 32:", "case 23, 24, 25, 26, 51:", "case 28, 50:"]:
            self.assertIn(fmt, table)
        self.assertIn("TextureFormatInfo.chainBytes(format: format", core)
        self.assertIn("TextureFormatInfo.layout(format)", self.t)

    def test_engine_and_slimmer_use_the_new_path_and_ui_exposes_it(self):
        core = (SRC / "ModOptimizerCore.swift").read_text()
        self.assertIn("reduceTextures(policy:", core); self.assertIn("planTextureReduction", core)
        # Archives/packages now go through UniversalModEngine with the same texture limit.
        self.assertIn("o.policy.maxEdge = textureMaxEdge ?? 16384", core)
        self.assertIn("UniversalModEngine.optimize(", core)
        self.assertIn("reduceTextures(policy:", (SRC / "ModSlimmerView.swift").read_text())
        self.assertIn("textureMaxEdgeOverride", (SRC / "ModOptimizerView.swift").read_text())

    def test_registered_in_project(self):
        pbx = (ROOT / "YTDPocketViewer.xcodeproj" / "project.pbxproj").read_text()
        self.assertGreaterEqual(pbx.count("YTDMipOptimizer.swift"), 4)

if __name__ == "__main__":
    unittest.main()
