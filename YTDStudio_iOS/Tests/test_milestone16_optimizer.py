from pathlib import Path
import unittest

ROOT = Path(__file__).resolve().parents[1]

class Milestone16OptimizerTests(unittest.TestCase):
    def test_optimizer_is_compiled_into_target(self):
        project = (ROOT / "YTDPocketViewer.xcodeproj" / "project.pbxproj").read_text()
        self.assertIn("TextureOptimizationView.swift in Sources", project)
        self.assertIn("TextureOptimizationView.swift", project)

    def test_real_image_optimizer_has_resizing_and_encoding(self):
        source = (ROOT / "YTDPocketViewer" / "TextureOptimizationView.swift").read_text()
        for token in ["CGImageSourceCreateThumbnailAtIndex", "kCGImageSourceThumbnailMaxPixelSize", "CGImageDestinationCreateWithURL", "CGImageDestinationFinalize", "kCGImageDestinationLossyCompressionQuality", "stripMetadata", "ShareLink"]:
            self.assertIn(token, source)

    def test_optimizer_is_reachable_from_asset_inspector(self):
        source = (ROOT / "YTDPocketViewer" / "GenericAssetInspectorView.swift").read_text()
        self.assertIn("Optimize Texture / Image", source)
        self.assertIn("TextureOptimizationView(sourceURL: fileURL)", source)

    def test_original_is_not_overwritten(self):
        source = (ROOT / "YTDPocketViewer" / "TextureOptimizationView.swift").read_text()
        self.assertIn("_optimized.", source)
        self.assertIn("temporaryDirectory", source)
        self.assertNotIn("moveItem(at: destinationURL, to: sourceURL)", source)

if __name__ == "__main__":
    unittest.main()
