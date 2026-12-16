# Milestone 19 — Native multi-import + Mod Optimizer workflow

## Import fix (priority 1)
- `ModDocumentPicker` presents `UIDocumentPickerViewController` directly from UIKit (`forOpeningContentTypes: [.item, .folder]`, multi-select, `asCopy: false`). It no longer depends on SwiftUI `.fileImporter` presentation, and no longer lists the app's custom `com.ytdstudio.gta-ytd` UTType (unregistered when running under LiveContainer, a likely cause of an empty/non-responsive picker).
- `ModImportWorker` opens each security-scoped URL, uses `NSFileCoordinator` (triggers iCloud download), walks picked folders, copies into `Application Support/YTDStudio/Projects/<id>/original/`, verifies the copied byte count, and computes a streaming SHA-256. Every failure becomes a visible message (empty file, >2 GB, unsafe path, copy mismatch, unreadable folder).
- The old single-file buttons now use the same presenter. `.fileImporter` remains only for the replacement-image picker.

## Mod Optimizer (Import → Scan → Preview → Optimize → Results → Export)
- **Scan**: signature-based detection (`AssetFormatRegistry`), YTD texture-format inventory, archive entry counts, SHA-256 duplicate groups (nothing deleted automatically), per-file include/exclude.
- **Intensity** (Lossless/Light/Balanced/Aggressive/Maximum) drives real engine parameters: YTD DXT1 scale (none/none/50%/50%/25%), loose-image max edge, JPEG quality. Lossless RSC7 recompression runs at every level.
- **Dry run**: shows the exact plan; writes nothing. No savings are predicted — only measured after processing.
- **Engine** reuses existing verified code: `YTDDocument.optimizeTextures`, `RSC7Recompressor`, `ModSlimmerEngine`; new ImageIO PNG/JPEG re-encoder (alpha-loss rejected, output re-decoded). Failed files never stop the batch; original bytes are kept in the output folder and marked Failed. Cancel stops after the current file.
- **Results**: sizes and SHA-256 are read from the files on disk. Per-file status Optimized / Unchanged / Skipped / Failed with validation Verified / Unverified / Failed.
- **Export**: ZIP of the optimized folder + `manifest.json` (original/output hashes, sizes, intensity, per-file notes). History screen lists saved projects.

## Not built (stated plainly)
DDS/TGA/BMP/WebP writing, BC7, YTD non-DXT1 textures, YDR/YFT internals, RPF rebuild, 7Z/RAR writing (output is ZIP), before/after slider, normal-map handling, dependency graph, VRAM measurement, pause/resume, background processing, per-category settings, RAR/7Z encrypted archives.

## Verification
Python contract tests pass (58). **Not compiled** — no Swift toolchain here. Build via GitHub Actions/Xcode, then test the picker and a small batch on device.
