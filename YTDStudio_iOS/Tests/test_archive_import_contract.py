import plistlib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
APP = (ROOT / "YTDPocketViewer" / "YTDPocketViewerApp.swift").read_text()
ARCHIVE = (ROOT / "YTDPocketViewer" / "ImportedFileWorkspaceView.swift").read_text()
PROJECT = (ROOT / "YTDPocketViewer.xcodeproj" / "project.pbxproj").read_text()
PLIST = plistlib.loads((ROOT / "YTDPocketViewer" / "Info.plist").read_bytes())


class ArchiveImportContractTests(unittest.TestCase):
    def test_archive_packages_are_linked_to_app_target(self):
        self.assertIn("https://github.com/kmworks/libarchive-swift", PROJECT)
        self.assertIn("productName = LibArchive", PROJECT)
        self.assertIn("https://github.com/weichsel/ZIPFoundation", PROJECT)
        self.assertIn("productName = ZIPFoundation", PROJECT)
        self.assertIn("packageReferences = (", PROJECT)

    def test_files_document_types_include_ytd_archive_and_rpf(self):
        identifiers = {
            entry["UTTypeIdentifier"]
            for entry in PLIST.get("UTExportedTypeDeclarations", []) + PLIST.get("UTImportedTypeDeclarations", [])
        }
        self.assertIn("com.ytdstudio.gta-ytd", identifiers)
        self.assertIn("com.ytdstudio.gta-mod-archive", identifiers)
        self.assertIn("com.ytdstudio.gta-rpf", identifiers)
        registered = {
            item
            for declaration in PLIST.get("UTImportedTypeDeclarations", [])
            for item in declaration.get("UTTypeTagSpecification", {}).get("public.filename-extension", [])
        }
        self.assertTrue({"zip", "rar", "7z", "oiv", "rpf", "lha", "lzh", "ar", "cpio", "iso", "warc", "mtree"}.issubset(registered))

    def test_picker_and_external_url_both_route_documents(self):
        self.assertIn("? [.item] : [.image]", APP)  # generic .item must stay allowed so unknown mod files are selectable
        self.assertNotIn("[.gtaYTD, .item]", APP)  # custom UTType is unregistered under LiveContainer; keep it out of the picker filter
        self.assertIn(".onOpenURL { url in", APP)
        self.assertIn("stageAndRoute(source)", APP)  # Milestone 22: picked files are copied into app storage first
        self.assertIn("routeImportedFile(staged)", APP)
        self.assertIn('"zip", "rar", "7z", "oiv"', APP)
        self.assertIn('ext == "rpf"', APP)
        self.assertIn("inspectFile(from: source)", APP)
        self.assertIn("GenericAssetInspectorView(fileURL:", APP)
        self.assertIn('Data("RSC7".utf8)', APP)
        self.assertIn('Data("RPF7".utf8)', APP)
        self.assertIn('0x37, 0x7A, 0xBC, 0xAF', APP)

    def test_file_provider_access_is_coordinated_and_scoped(self):
        self.assertIn("startAccessingSecurityScopedResource()", ARCHIVE)
        self.assertIn("NSFileCoordinator", ARCHIVE)
        self.assertIn("FileHandle(forReadingFrom:", ARCHIVE)

    def test_extraction_uses_safety_preflight_and_safe_writer(self):
        self.assertIn("25_000", ARCHIVE)
        self.assertIn("1_073_741_824", ARCHIVE)
        self.assertIn("isSafeArchivePath", ARCHIVE)
        self.assertIn(".safeWrites", ARCHIVE)
        self.assertIn(".noOverwrite", ARCHIVE)

    def test_oiv_repack_requires_manifest_and_zip_output(self):
        self.assertIn("containsOIVManifest", ARCHIVE)
        self.assertIn('"assembly.xml"', ARCHIVE)
        self.assertIn("zipItem(at:", ARCHIVE)
        self.assertIn("(isOIV ? \".oiv\" : \".zip\")", ARCHIVE)


    def test_archive_entries_have_a_real_open_action(self):
        self.assertIn("data(forEntryPath: entry.path, in: archive)", ARCHIVE)
        self.assertIn("onOpenFile(outputURL)", ARCHIVE)
        self.assertIn("128 * 1024 * 1024", ARCHIVE)

    def test_generic_asset_inspector_is_compiled_into_the_target(self):
        inspector = ROOT / "YTDPocketViewer" / "GenericAssetInspectorView.swift"
        self.assertTrue(inspector.is_file())
        self.assertIn("GenericAssetInspectorView.swift in Sources", PROJECT)
        self.assertIn("ShareLink(item: fileURL)", inspector.read_text())

    def test_common_gta_assets_are_registered_for_open_in(self):
        identifiers = {item.get("UTTypeIdentifier") for item in PLIST.get("UTImportedTypeDeclarations", [])}
        self.assertIn("com.ytdstudio.gta-asset", identifiers)
        extensions = {
            ext for item in PLIST.get("UTImportedTypeDeclarations", [])
            for ext in item.get("UTTypeTagSpecification", {}).get("public.filename-extension", [])
        }
        self.assertTrue({"dds", "ydr", "ydd", "yft", "ybn", "ycd", "ymap", "ytyp", "fxc", "obj", "dae", "scn", "usdz", "stl", "ply"}.issubset(extensions))

    def test_rpf7_reader_is_integrated_and_encryption_is_not_bypassed(self):
        reader = ROOT / "YTDPocketViewer" / "RPF7ArchiveReader.swift"
        self.assertTrue(reader.is_file())
        self.assertIn("RPF7ArchiveReader(url: staged)", ARCHIVE)
        self.assertIn("RPF7ArchiveReader(url: archive).extract", ARCHIVE)
        self.assertIn("forceRPF", APP + ARCHIVE)
        self.assertIn("RPF7 OPEN writer | Write / round-trip tested", (ROOT / "FORMAT_CAPABILITIES.md").read_text())
        self.assertIn("AES-encrypted TOC", reader.read_text())


    def test_signature_registry_is_compiled_and_used_by_generic_inspector(self):
        registry = ROOT / "YTDPocketViewer" / "AssetFormatRegistry.swift"
        inspector = (ROOT / "YTDPocketViewer" / "GenericAssetInspectorView.swift").read_text()
        self.assertTrue(registry.is_file())
        self.assertIn("AssetFormatRegistry.swift in Sources", PROJECT)
        self.assertIn("AssetFormatRegistry.inspect(url: fileURL)", inspector)
        source = registry.read_text()
        for signature in ["RSC7", "RPF7", "DDS ", "PNG", "PDF"]:
            self.assertIn(signature, source)
        self.assertIn("signatureMismatch", source)
        self.assertIn("extensionOnly", source)

    def test_registry_does_not_claim_model_parser_or_editor(self):
        source = (ROOT / "YTDPocketViewer" / "AssetFormatRegistry.swift").read_text()
        self.assertIn("format-specific parser", source)
        self.assertIn("not be editable", source)


if __name__ == "__main__":
    unittest.main()
