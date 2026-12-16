# Milestone 18 — Import picker fix

**Bug:** the home screen attached two `.fileImporter` modifiers to one view (file import and replacement-image import). SwiftUI only reliably presents the last one, so "Import file or archive" did nothing on device.

**Fix:** one shared `.fileImporter` driven by an `ImporterKind` (`.file` / `.image`). Existing call sites (`showImporter = true`, `showImageImporter = true`) are unchanged. Regression test: `Tests/test_import_picker_regression.py`.

**Not verified:** not compiled here (no Swift toolchain). Confirm via the GitHub Actions build, then test the Import button on device.
