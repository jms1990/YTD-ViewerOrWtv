# Milestone 22 — Import / Export pipeline fix

**Scope:** file import and export only. Optimizer, mip/texture logic, compression, scaling, rebuilding and validation are untouched.

## What was wrong (found by static trace; NOT reproduced on a device — see "Not verified")
1. Every import relied on **in-place, security-scoped provider URLs** (`asCopy: false`). Under LiveContainer / provider quirks those URLs can be unreadable or vanish, and the home screen then handed the *picker URL itself* to async tasks and to sheets (archive workspace, YTD loader) that read it later — after the picker, scope and sheet lifecycle had moved on.
2. The home screen never copied the picked file into app storage; only the Mod Optimizer did.
3. Export had no verification: `ShareLink` on a ZIP built synchronously on the main thread, no empty-file check, no confirmation that anything was saved, and a single optimized file was always wrapped in a ZIP (wrong name/extension for a standalone YTD).

## Changes
- `ModDocumentPicker`: file picking now uses `asCopy: true` (iOS copies the file into the app sandbox *before* calling back). Folder picking is a separate picker (`pickFolder()`, "Import a folder instead"), because iOS cannot copy folders.
- `ImportStager` (new, in `ModImportManager.swift`): every home-screen open (picker, `.fileImporter`, `onOpenURL`) is copied into `Application Support/YTDStudio/Inbox/<uuid>/<name>` off the main thread with the progress overlay, size-verified, then routed. Errors always surface in the alert. Picker temp copies are deleted after import; user originals are never deleted.
- `ModDocumentExporter` + `SaveToFilesButton` (new): native "Save to Files" (`UIDocumentPickerViewController(forExporting:asCopy:)`). Refuses empty/missing files; success text appears only after iOS reports the saved URL; cancel is not success.
- Mod Optimizer export (`ModExportBuilder`): built off-main from `optimized/` only. One output file → exported as-is (same name + extension). Several → ZIP that is re-opened and checked (every file archived, non-empty). Save to Files + Share both offered.
- Standalone YTD optimize/rebuild results: added "Save … to Files" beside the existing Share button.
- Second-pass audit: "Save to Files" also added to Mod Slimmer (slimmed archive), archive workspace (rebuilt ZIP/OIV) and the standalone image optimizer. Mod Projects "Import assets" moved off the in-place `.fileImporter` onto the same copy-into-app picker. Deliberately left alone: the home-screen image-replacement `.fileImporter` (read synchronously inside its callback) and the hex/metadata/inspector Share buttons (edits, not optimizer output).
- `SampleFiles/YTD_Studio_Import_Test.zip`: ready-made ZIP for the device checklist.

## Not verified (no Swift toolchain / device in the authoring environment)
Not compiled. Not run on simulator or iPhone. Python tests are static contract checks. Run the GitHub Actions build, then the device checklist below.

## Device checklist
1. Files → pick `YTD_Studio_Import_Test.zip` → Open → progress overlay → archive workspace shows the ZIP name.
2. Pick `04_a_sext_stripperinfernus.ytd` → YTD opens; Optimize; "Save optimized YTD to Files" → On My iPhone → green "Saved …_optimized.ytd".
3. Optimizer: Import Mods to Optimize → ZIP + YTD → Scan → Optimize → Prepare export → Save to Files. Re-open the saved file from Files (non-zero size, right extension).
4. Try a folder via "Import a folder instead", an iCloud Drive file, and cancel each sheet (no success message on cancel).
