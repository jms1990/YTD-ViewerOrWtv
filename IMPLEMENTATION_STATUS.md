# YTD Studio — Implementation Status

Read this first in every session; update it after meaningful work. Phase 1–3 history is kept in
`YTDStudio_iOS/IMPLEMENTATION_STATUS.md`.

**Evidence levels.** `PY` = Python reference test. `SWIFT-LINUX` = compiled with swiftc 6.0.3 on Linux and run
by `Tests/*.sh` against real sample files. `CI-MACOS` = compiled/run on the macOS GitHub runner.
`IOS-BUILD` = part of a successful Xcode iOS build. `DEVICE` = run on an iPhone. `GAME` = loaded in GTA V.
Builds through commit a27264b reached `IOS-BUILD` (GitHub Actions, verified IPA). Nothing has reached `DEVICE` or `GAME`.

## Architecture
- `YTDStudio_iOS/` is the editable source tree (Xcode project `YTDPocketViewer.xcodeproj`, app sources in
  `YTDPocketViewer/`, tests in `Tests/`, Python references in `Tools/`, real samples in `SampleFiles/`).
- `YTD_Studio_update.zip` is what `.github/workflows/ios.yml` (and `codemagic.yaml`) extract and build. It is
  generated from the tree: `python3 scripts/source_archive.py pack`. CI fails if they differ (`… check`).
- Engines are Foundation-only Swift files, compiled into the app AND into `Tests/test_engines_runtime.sh`
  (swiftc on Linux/macOS): `StudioPlatform`, `YTDCore`, `BlockResampler`, `YTDMipOptimizer`, `RPF7ArchiveEditor`,
  `RPFTexturePipeline`, `GTAResourceEngine`, `PluginScriptAnalyzer`, `ZipArchive`, `AudioEngine`, `OIVPackage`,
  `UniversalModEngine`. SwiftUI screens sit on top (`ModAnalyzerView`, `RPFPipelineView`, existing views).
- The compiler fixes that `ios.yml` used to patch into the extracted archive at build time are now in the
  source; the workflow only verifies they are present.

## Branch / commit
Work branch `claude/complete-ytd-studio` (based on `main` @ `e2b08cd`). **Not pushed** — see Blockers.

## Completion matrix
| Area | Parse | Modify / rebuild | Evidence | Notes |
|---|---|---|---|---|
| RPF7 open/browse/extract/replace/insert/delete/rebuild | yes | yes | PY, SWIFT-LINUX | unencrypted/OPEN only; AES/NG refused by design |
| 7FPR byte-swapped magic | diagnose | opt-in, reversible (new file) | PY, SWIFT-LINUX | |
| Nested RPF → YTD → reduce → rebuild inner+outer → validate | yes | yes | PY, SWIFT-LINUX (real michael YTD in a 2-level archive) | source SHA-256 re-checked |
| YTD v13 textures | yes | mip-drop reduction, DXT1 replace (UIKit) | PY, SWIFT-LINUX | |
| Texture formats reduced | DXT1/3/5, BC4, BC5, BC7, 8/16/32-bit uncompressed | mip-drop, no re-encode | SWIFT-LINUX | |
| Texture formats preserved | ETC*, BC6H, unknown FourCC/codes, cube/volume, shared storage | never touched | SWIFT-LINUX (ETC1 FourCC test) | raw code shown, no guessing |
| Format conversion (e.g. BC7→BC1) | — | **not implemented** | — | needs an encoder per format |
| Embedded textures in YDR/YDD/YFT/YPT | validated scan | mip-drop reduction | SWIFT-LINUX (synthetic v165) | real sample YDR has no graphics segment, so no real embedded-texture file was tested |
| GPU-memory estimate | from w×h×format×mips | before/after per policy | SWIFT-LINUX | estimate, not runtime measurement |
| Per-texture policy | max/min edge, per-id caps, deselect, keep normal/specular maps, decal limit | — | SWIFT-LINUX | settings screen exposes them |
| RSC7 header/inflate/integrity for every y* resource | yes | — | SWIFT-LINUX (ytd/ydr/ybn/ytyp samples) | version mismatch = warning only |
| YTYP/YMAP/YMT/YMF meta (self-described schema) | full decode, dependencies | in-place scalar edits (float/u32/hash) with re-parse + byte diff check | SWIFT-LINUX (real michael_de_santa.ytyp) | XML/OpenFormats variants not parsed |
| YBN | root bound type/radius/box | read-only by design | SWIFT-LINUX (real ybn) | collision never auto-modified |
| YCD/YNV/YND/YLD/YED | header, integrity, strings | preserved | SWIFT-LINUX (header path) | no structure parser yet |
| YDR/YFT structure (LODs, shaders, materials) | strings + pointer census only | — | — | **not implemented** |
| ZIP read/write (stored+deflate, ZIP64, CRC) | yes | yes | SWIFT-LINUX (incl. third-party ZIP) | 7z/RAR/TAR via existing libarchive path |
| OIV | assembly.xml, plan, conflicts, missing sources | install add/delete (loose, archive, nested) + text append; backup + rollback | SWIFT-LINUX (synthetic OIV) | XML/XPath and text insert/replace are shown, not applied; nothing executed |
| ASI/DLL (PE32/PE32+) | arch, imports, exports, .NET/CLR, AnyCPU | never modified | SWIFT-LINUX (3 real DLLs: x64, x86, .NET) | static analysis only |
| Scripts (.cs/.lua/.js/.ini/.json/.xml) | deps, syntax checks | — (existing metadata editor edits text) | SWIFT-LINUX | |
| WAV/Ogg/MP3 | yes | — | SWIFT-LINUX (generated WAV) | |
| AWC | header/streams/chunks, PCM→WAV export | no rebuild | SWIFT-LINUX (synthetic only) | layout from public CodeWalker; no real AWC tested; encrypted AWC refused |
| REL | type + length only | never modified | — | |
| Universal import → analyse → optimise → export | folder, ZIP, OIV, RPF (nested), single files | textures only; others byte-identical | SWIFT-LINUX | duplicates by SHA-256, unresolved references listed |
| Mod Analyzer screen, inspector engine panel, processing settings | — | — | **not compiled** | SwiftUI cannot be built on Linux |
| BinaryHexEditorView.swift | — | — | — | present but not in the target and unused (disconnected) |

## Session 7 — graphics memory the game allocates (Blood of the Fallen: 118 MB → 118 MB)
**Reported:** after optimisation the files were smaller, but GTA V still said the mod needs 118 MB of graphics memory.
**Root cause (in code):** `YTDDocument.reduceTextures` (`YTDMipOptimizer.swift`) shrank pixel data *in place* and
zero-filled the freed bytes, leaving the RSC7 graphics page flags unchanged. Its own header comment said so ("does not
shrink the resource's declared (streaming) size"). Those flags declare the pages the game allocates, and
`RPF7ArchiveWriter`/`RPF7ArchiveEditor` copy them into the RPF table of contents. So the file compressed smaller (zeros)
while the declared requirement stayed identical. A repacker existed only in the untested `GraphicsMemory.swift`
`compacted()` (used by one secondary screen). Budgets were also compared with the header estimate (e.g. 24 MB) instead
of the declared size (32 MB), so a file could be called "fits" while the game would still refuse it.
**Fix:**
- `RSC7PageLayout.pack` (packs blocks into pages, best fit, page-boundary safe, flag limits respected) and
  `YTDDocument.repackGraphics`. `reduceTextures` now re-lays-out the graphics segment and writes new graphics flags
  (version bits preserved), then validates: the system segment may differ only in texture data pointers, the declared
  size must drop, every texture must re-parse as planned.
- Plain YTDs only. Embedded YDR/YFT dictionaries share the segment with vertex/index buffers: there the declared size
  is reported unchanged, with a warning, never faked (`repackBlocker`).
- Lossless page repack for unmodified dictionaries with wasted pages (`repackedWithoutChanges`). `compacted()` now
  delegates to it.
- Every report separates **file size**, **estimated texture memory** and **declared graphics memory**: the Analyzer
  predicts the after-figure with the same packer, the RPF pipeline sums its members, `OptimizeResult.declaredBefore/After`
  and `ItemResult` store per-file declared and per-texture before/after (`TextureChange`, re-read from the written file).
  When the declared memory did not drop, the result says "NOT reduced" in the log, Mod Optimizer and Analyzer.
- Budgets use `GraphicsBudget.requiredBytes` = max(estimate, declared) for plain YTDs.
- Accounting fix: when a file's output is discarded, its GPU/declared savings are reverted (previously still counted).
- Verification: a texture planned for reduction that is unchanged in the written file fails the file (original kept).
**Tests (SWIFT-LINUX):** engine runtime **224 passed, 0 failed**.
- Packer: flags decode to the size, no overlap, no block crosses a page.
- Synthetic Blood-of-the-Fallen-style `fxdecal.ytd` (4096×2048 + 2048² DXT5 alpha decals, BC5 normal map, single-mip
  FX texture, DXT1 bullet hole, unknown format), declared **32 MB**:
  - 1024 px blood/decal limit gives **7 MB**, inside an OIV and inside an RPF (checked in the RPF TOC flags).
    Surviving mips are byte-identical, so alpha is preserved; aspect ratio and format are kept; the unknown format is kept.
  - 512 px resamples the single-mip FX texture.
  - "Original resolution" reports NOT reduced.
  - A 28 MB budget (estimate 24, declared 32) is now reduced (to 20 MB).
  - A vehicle mod with a 2048 px limit goes from 32 to 20 MB.
  - A padded 64 MB layout repacks losslessly to 32 MB.
- Python 124 OK.
**Not verified:**
- The real Blood of the Fallen files (not available here).
- Whether the game's message uses exactly the page-flag size: this is inferred from the format, as it is the only size
  the game is given before loading.
- In-game loading and the iOS port's texture-format support.

## Session 6 — graphics-memory budget and lower-resolution files (fxdecal.ytd warning)
The game warns "x64/textures/fxdecal.ytd needs ??? MB of graphics memory … A smaller version can be made on a
computer from the download's lower-resolution files (make_mod_rpf.py import-oiv --use)". The PC script's source
was not available (its repository is not reachable from this session), so the behaviour was implemented from
that description: `GraphicsBudget.swift` + `UniversalModEngine.budgetPlan`.
- Every texture dictionary (loose, in ZIP/OIV, nested; embedded YDR/YFT/YPT; inside RPF via `policyFor`) is
  estimated (sum of stored mip levels from width × height × format × mips; driver padding not modelled).
- Over budget → use a smaller copy of the same file from the download (`TextureAlternativeIndex`: same file
  name AND identical texture names, largest copy that fits) → otherwise halve the size limit until it fits.
  The written file is re-parsed and its estimate recalculated; texture count and names must be unchanged.
- Per-category limits (vehicles, peds, blood & decals, environment, weapons, other — from folder/file names),
  "Original resolution", 4K/2K/1K/512/256, custom maximum, budget presets or automatic (RAM/48, 32–256 MB).
- Not covered: lower-resolution copies inside RPF archives are not indexed (loose/ZIP/OIV only); the game's real
  limit is unknown, so the budget is user-set; nothing verified on a device or in the game.
- Tests: engine runtime **162 passed, 0 failed** (synthetic Blood-FX-style download: over-budget detection,
  alternative used byte-for-byte, assembly unchanged, downscale-to-fit when no copy, mismatched names rejected,
  vehicle limit inside an RPF). Python 124 OK.

## Session 5 — optimizer engine overhaul (184.7 MB → 184.7 MB report)
Root cause: the **Mod Optimizer** screen (`ModOptimizerCore.swift`) sent OIV/ZIP to the old `ModSlimmerEngine`,
which only re-zipped and touched top-level YTDs with mip chains. It never opened nested RPFs, textures without
mipmaps, loose DDS or model-embedded textures, so the repacked OIV came out the same size.
- Mod Optimizer now plans from a dry run of `UniversalModEngine.analyze` and optimises YTD/YDR/YDD/YFT/YPT/RPF/
  ZIP/OIV/DDS/all RSC7 with `UniversalModEngine.optimize`. 7Z/RAR/TAR/CAB are extracted with libarchive and their
  contents optimised (exported as ZIP: no 7Z/RAR writer).
- New algorithms: opaque DXT5 → DXT1 (alpha checked per texel; colour endpoints re-ordered, not re-encoded, so
  every texel decodes identically, at half size) for YTD and DDS. Box-filter resize for uncompressed formats.
  Lossless RSC7 recompression inside packages.
- Per-file results (`ItemResult`): optimized / partially optimized / unchanged / skipped / failed, with sizes on
  disk, method and notes. One failed file keeps its original and never stops the rest of the mod. Outputs that
  are larger are discarded. A missing size measurement is never shown as 0 bytes.
- Tests: engine runtime **145 passed, 0 failed** (Linux): random-block DXT5→DXT1 equivalence, real-sample
  conversion, 37-byte/empty/corrupt/misleading files, failure isolation, exact totals on a 100 MiB archive.
  Python **124 OK** (two contract tests updated to the moved code).

## Tests (Session 4, Linux)
- `python3 -m unittest discover -s Tests` → **124 OK** (118 earlier + 5 engine contract + updated M21 contract).
- `Tests/test_engines_runtime.sh` → **122 passed, 0 failed** (includes ZIP ▸ OIV ▸ content textures, loose DDS, resizing of textures without mipmaps); with `PE_SAMPLES` pointing at three real Windows
  DLLs from PyPI wheels (markupsafe win_amd64/win32, pythonnet `Python.Runtime.dll`) all three parse correctly.
- `test_rpf7_editor_runtime.sh`, `test_rpf7_reader_runtime.sh`, `test_dds_export_runtime.sh`,
  `test_bc45_resampler_runtime.sh` → pass (the BC4/5 resampler failed to type-check before this session; fixed).
- Memory (Linux proxy, not iOS): reducing a 4096×4096 DXT5 texture in a 33.7 MB inflated YTD peaked at
  254 MB RSS before, **210 MB** after removing a duplicate inflate and zero-copy zlib buffers.

## Bugs fixed this session (would have broken the iOS build or results)
1. `RPF7ArchiveEditor.swift` declared `Data.u16/u32` identical to the app's → "invalid redeclaration" in any
   build that contains both (every Phase 2 iOS build). Renamed to `le16/le24/le32`.
2. `BlockResampler.distance` timed out the type checker. Rewritten.
3. Workflow edits to `GenericAssetInspectorView.swift` replaced the view body at build time, so source edits
   there were silently discarded. Baked into source; workflow now verifies.
4. .NET AnyCPU assemblies were reported as 32-bit-only. OIV rollback could restore a file the install created.

## Blockers
- **iOS build:** runs on GitHub Actions for every push to `claude/complete-ytd-studio` (PR #1).
- **Not implemented (needs a full encoder or game keys):** BC1/BC3/BC7 encoding from raw pixels, BC7 resize,
  mipmap generation for block formats beyond halving, AWC/audio rebuild, NG/AES-encrypted RPF members,
  YDR/YFT geometry optimisation. These are reported, never claimed.
- **Device / game:** no iPhone or GTA V available; LiveContainer install/launch and in-game loading unverified.
- No real AWC, real embedded-texture YDR/YFT, or the user's `_ios_car_textures.rpf` were available.

## Exact next task
1. If the latest Actions run fails, read "Show first compiler errors" / `YTDStudio-build-logs`, fix in
   `YTDStudio_iOS/`, `python3 scripts/source_archive.py pack`, commit, push, repeat.
2. Run Mod Optimizer on the user's Blood of the Fallen OIV with a Blood & decals limit (e.g. 1024 px). Record
   "Graphics memory the game allocates" before → after and the number the game reports after installing; if the
   game's number does not follow the page-flag figure, capture the installed fxdecal.ytd for analysis.
3. On success download `YTDStudio-LiveContainer-IPA` (IPA + `.sha256` + build info), install on the iPhone Air,
   run the Mod Analyzer on `SampleFiles/YTD_Studio_Import_Test.zip` and on the real `_ios_car_textures.rpf`
   (enable 7FPR in Settings ▸ Processing), record texture format codes and memory (Xcode/Instruments).
