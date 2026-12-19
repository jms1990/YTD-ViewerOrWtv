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
  `UniversalModEngine`, `ModIntegrity`, `ModIntelligence`, `IOSPortCompatibility`, `BlackPortRuntime`, `BlackPortDiagnostics`, `MemoryGovernor`, `MemoryFit`, `AudioOptimizer`, `TextureCodec`, `BlackPortPackage`, `StudioStorage`. SwiftUI screens sit on top (`ModAnalyzerView`, `RPFPipelineView`, existing views).
- The compiler fixes that `ios.yml` used to patch into the extracted archive at build time are now in the
  source; the workflow only verifies they are present.

## Branch / commit
Work branch `claude/complete-ytd-studio` (based on `main` @ `e2b08cd`), pushed; draft PR #1. Every push builds the IPA on GitHub Actions.

## Completion matrix
| Area | Parse | Modify / rebuild | Evidence | Notes |
|---|---|---|---|---|
| RPF7 open/browse/extract/replace/insert/delete/rebuild | yes | yes | PY, SWIFT-LINUX | unencrypted/OPEN only; AES/NG refused by design |
| 7FPR header (GTA V's own byte order — corrected in Session 11) | yes | opened by default; new archives written as 7FPR; "RPF7"-byte headers fixable | PY, SWIFT-LINUX | see Session 11 |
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

## Session 16 — Black Port: per-file graphics limit (Blood of the Fallen "needs 99 MB"), Mods-folder package, sound checks, compatibility statuses

**Reported.** After Black Port Balanced, the port still said "x64/textures/fxdecal.ytd needs 99 MB of graphics
memory, too much to load" (the original was about 118 MB). Some splatter and floor decals were missing.

**Root cause (found in YTD Studio's code; reproduced with synthetic files).**
1. Black Port presets are a budget for the *whole mod's* estimated peak: 15 % of the modeled texture ceiling for
   Balanced, which is 96 MB on a BC-decoding device and more on others. `BlackPortOptimizer.budgetOptions`
   switched the per-file limit off (`perFileBytes = nil`). One file can be under the mod's budget and still over
   the port's per-file limit. The new test shows Balanced leaving the decal file at full size
   ("root cause reproduced").
2. Blood, decal and wound textures were never reduced below their 256 px floor. Log feedback halved the blamed
   textures "once more, never below the floor", so a decal dictionary already at 256 px could not get smaller.
3. The port refuses the **whole file**, so every texture in it is missing. That is why some decals disappeared
   while the rest of the mod worked. It is not texture damage.
4. Mod Optimizer's Automatic per-file budget (1/48 of RAM, 32–256 MB, so about 170 MB on 8 GB) is above a file
   the port refuses at 99 MB.

The port's own limit and formula are **not published**. That message isn't in the newest public source
(HoopersSkyy fork v1.4.3). The forks kaolatex (empty), omarkebrit and uxsmr are older or empty, and upstream
kevinerikjs is no longer reachable. No exact limit is assumed.

**Fix.**
- `PortFileMemoryRule` (BlackPortRuntime.swift) records each refusal ("<file> needs N MB of graphics memory") from
  the pasted log or screenshot.
  - Calibration: port figure ÷ YTD Studio figure for the same file as loaded. That is this screen's last export,
    otherwise the imported mod. YTD Studio's figure (`graphicsFigure`) is the larger of the RSC7-declared graphics
    segment and the stored chains.
  - Target: half the smallest refused figure, since the refused figure is only an upper bound. It halves again
    with each new refusal. You can also set your own limit.
- `BlackPortPlanner.plan(fileLimit:)` brings every file under the limit first.
  - Order: lowest category tier first, largest texture first, category floors first.
  - Then down to 64 px (`PortFileMemoryRule.minimumEdge`) for that file only. A smaller decal shows; a refused
    file shows nothing.
  - "Keep" (cap 0) is never reduced. An impossible limit is reported, not called a success.
- The optimiser re-measures each pass against the per-file limit too, and reports files still over it.
- `GraphicsBudget.automaticBytes` uses the learned limit when it is lower, so the Mod Optimizer can't call a
  refused file "within budget".
- `BlackPortTextureChange` lists every texture, before → after, re-read from the export: dimensions, format,
  mips, GPU estimate, alpha coverage, and method (unchanged / top mip levels dropped, no re-encode / resampled and
  re-encoded). It is shown in the Result section and in the report.

**Measured (SWIFT-LINUX, synthetic fxdecal.ytd, 26 decal textures, most already at 256 px).**
- Balanced alone: 3.5 MB → 3.5 MB.
- The port's figure is simulated at 4× YTD Studio's, i.e. 14.0 MB refused; target 1.8 MB.
- After: 1.6 MB, about 6.5 MB in the port's measure. All 26 textures kept, alpha coverage 70–75 % unchanged,
  formats and mip chains kept, and the export passes functionality verification.
- A second refusal lowers the target to 0.8 MB.
- The real 99 MB file was not available, and no in-game result exists.

**Black Port install package (new `BlackPortPackage.swift`).**
- Rules come from the port's docs/MODS.md, NativeAssets.m, NativeOIV.m, EngineHost.c and CHANGELOG v1.4.2 (MIT;
  nothing copied).
- The package is "<mod> (Black Port Mods).zip" with one top folder `<mod>/`, the same layout as the port's own
  "each mod gets its own folder":
  - game paths as on PC (x64e.rpf/…, update/update.rpf/common/…, common.rpf/…);
  - .oiv files, and .asi with their .ini, at the top of the mod's folder;
  - whole audio archives under x64/audio/sfx/.
- Conversions YTD Studio really performs:
  - an **unpacked add-on pack** (a folder with its own setup2.xml) is packed into `dlc.rpf` with the OPEN header
    and re-read;
  - archives saved without encryption (NONE) or with "RPF7" header bytes are fixed **on a copy**.
- Not packaged, and listed with the reason:
  - unsupported files (.NET / RPH, Enhanced resources, archive inside an archive, new files inside archives);
  - PC-only files (gameconfig, dlclist, loaders, limit adjusters);
  - documentation;
  - files that need manual placement.
- The package is re-opened and checked file by file: one top folder, every path one the port reads, SHA-256 equal
  to what was written. A file still over the per-file limit, or needing a conversion YTD Studio didn't make,
  stops it being called valid.
- The port's Mods folder belongs to its app, so the package is saved through Files. The instructions name
  "On My iPhone › GTA V Port › Mods" (from MODS.md). YTD Studio never claims to write there.

**Compatibility statuses** (`BlackPortCompatibilityValidator`), per file and overall:
- **Compatible**
- **Compatible after optimization** (16 MB-in-archive limit, per-file graphics limit)
- **Compatible after conversion** (header fix, unpacked pack → dlc.rpf)
- **Partially compatible**
- **Unsupported by Black Port**
- **Requires manual installation** (no game folder and no unique match in the port's game file index; settings
  files the game has in several places)
- **Cannot be verified**:
  - replacements inside archives without the game file index;
  - .asi scripts;
  - audio_rel.rpf from another PC version (untested per MODS.md);
  - a sound definition that names a missing file.

The statuses describe structure only. "Tested in game" and "Confirmed working" stay your own toggles.

**Sound checks:**
- AWC containers parse (encrypted ones are identified; damaged and console files are reported).
- `<x>_game.dat151.rel` is checked for its `<x>_sounds.dat54.rel` pair.
- Every audio `<filename>` in content.xml / setup2.xml is checked against the mod's files (wave folders and
  `.dat` → `.dat151.rel` naming).
- Hashes inside .rel files are not resolved.

**Acceptance tests (engines 548/0, SWIFT-LINUX; all synthetic, no private mod files):**
- **A:** the fxdecal regression above.
- **B:** an engine-sound mod: unpacked pack → dlc.rpf, dependencies found, missing amp.dat10 reported, audio archive
  placed, audio_rel.rpf flagged, readme left out, package re-read with the OPEN header.
- **C:** a vehicle mod:
  - a model in vehicles.rpf is "Cannot be verified" without the game file index and "Compatible" with it;
  - the Enhanced model is unsupported;
  - a texture over the limit is "after optimization", and the package isn't valid until it is optimised;
  - handling.meta is placed and carcols.meta is manual; with the index, carcols.meta is placed;
  - overall: "Partially compatible".
- **D:** a nested path into the game's own DLC pack is unsupported (not mistaken for a new pack); an add-on
  dlc.rpf with a nested vehicles.rpf and a NONE header is fixed on a copy, same size, original unchanged.
- **E:** tampered contents and a wrong top folder are caught; a download with nothing installable is "Cannot be
  verified", never "Compatible".
- **F:** a data-file mod is Compatible and packaged at the documented path; no status claims in-game results; an
  .oiv goes into the mod's folder as it is and is "Partially compatible" when the port leaves operations out.

**Format matrix for the Black Port target (what YTD Studio does, as of this session).**

| Format | Analyse | Optimise | Black Port placement / check |
|---|---|---|---|
| YTD (and embedded textures in YDR/YDD/YFT/YPT) | textures, formats, mips, alpha, declared memory | mip drop (lossless), filtered resample + re-encode, generated mip chains, per-file limit | game path; 16 MB inside archives; per-file graphics limit; Legacy/Enhanced version |
| YFT/YDR/YDD | RSC7 header, version, embedded textures | embedded textures only (geometry never) | game path; version 162/165 vs 171/159 Enhanced |
| YPT | particle textures | textures only | game path; archive-within-archive |
| RPF (OPEN/NONE, nested) | tables, nested archives, versions | rebuild with reduced resources; NONE → OPEN; RPF7 → 7FPR | x64/audio/sfx whole archives; add-on dlc.rpf |
| Unpacked DLC pack folder | setup2/content.xml | packed into dlc.rpf (OPEN) | update/x64/dlcpacks/<pack>/dlc.rpf |
| OIV | assembly, operations, conflicts | content optimised | placed as-is; operations the port leaves out listed |
| AWC | streams, codec, chunks, encrypted/console | PCM → GTA ADPCM, safe resample (Session 13) | structure check |
| REL (dat151/dat54/dat10) | type/length; content.xml references; game/sounds pair | never modified | dependency check; audio_rel.rpf "Cannot be verified" |
| META/XML/DAT | parse, references | never modified | game path, or manual when ambiguous |
| ASI/INI | PE analysis | never modified | top of the mod folder; "Cannot be verified" |
| DLL (.NET/RPH) | PE/CLR analysis | never | Unsupported by Black Port |
| YBN/YNV/YCD/YMAP/YTYP | headers / meta | never modified | game path |

**Not done / limits.** No in-game or on-device run. The port's per-file limit is learned from its messages, never
assumed. Packaging a mod that ships both an unpacked pack folder and the same dlc.rpf keeps the dlc.rpf and reports
the conflict. The SwiftUI changes (Black Port screen: per-file limit row, texture before → after list, install
package section) can only be compiled on the macOS CI.

## Session 15 — texture codec: decode → filter → encode, generated mip chains, reconstruction

**Why.** Dropping top mip levels is lossless and stays the first choice. Textures stored without a chain (common
in decal and blood mods) could only be halved by re-fitting each BC block, a crude encoder, and DXT3 not at all.
Mip chains couldn't be generated, and nothing could be enlarged.

**New: `TextureCodec.swift`.**
- **Decode and encode:** BC1 (with punch-through), BC2, BC3, BC4 and BC5, plus A8R8G8B8, X8R8G8B8, A8B8G8R8, A8,
  L8 and A8L8.
  - The block layouts follow the public Direct3D BC1–BC5 definitions.
  - The encoder is original: principal-axis endpoints, a bounding-box alternative, and least-squares endpoint
    refinement. Colour error is weighted by luminance, and by alpha for BC2/BC3. BC3/BC4 alpha uses both the
    8- and 6-interpolant modes.
  - BC7 and 10-bit formats are refused (no encoder) and are kept unchanged.
- **Filtering:**
  - Colour is filtered in linear light with premultiplied alpha. Texels that end at alpha 0 keep their straight
    colour, so packed alpha masks are not blackened.
  - BC5 normal maps are unpacked, renormalised and repacked. Other normal maps are filtered as stored data,
    because their swizzle isn't known.
  - Integer reductions use an area (k×k) average; other ratios and enlargements use Lanczos-3. Rows are streamed,
    so no full float copy is held.
  - Alpha-test coverage is preserved for cut-out textures.
- **Pipeline:** `TextureReencoder.rebuild` decodes, filters, builds the mip chain and encodes. Every level is
  decoded again and checked (gross-failure gate: 20 dB at 32 px and above), and transparency is checked. If a check
  fails, the old block refit is used.
- **Wiring:**
  - `YTDDocument.reduceTextures` for textures without mips (YTD, OIV, ZIP and RPF, nested included).
  - `DDSTextureReducer` for loose DDS files.
  - Settings ▸ Processing: "Re-encode resized textures with a quality filter" (on) and "Generate mipmaps for resized
    textures that had none" (off; it adds ⅓ of the resized level).
- **Reconstruction:** `TextureReconstruction.enlargedDDS` (deblock, Lanczos-3, halo-free sharpening, new chain, same
  format), under a texture dictionary's "Export reconstructed 2× copies (DDS)". It is labelled as needing 4× the
  memory. It is classical image processing: **no machine-learning model is shipped**, so there is no AI
  super-resolution.

**Measured (Swift-Linux, synthetic scene rendered with area sampling in linear light):**
- 512 → 256 DXT5: the new path scores 40.82 dB colour / 49.57 dB alpha against the reference; the old block refit
  scored 39.71 / 48.55.
- Smooth gradient round trip: BC1 45.3 dB, BC3 45.3 dB, BC4 and BC5 exact.
- Cut-out splat coverage at 32 px: 0.233 vs 0.233 at the top level.
- Single-mip 1024² DXT5 decal → 256² with a 7-level chain: 44.0 dB, transparent area 0.697 → 0.697. Declared
  graphics memory of the test dictionary 2.0 → 0.2 MB.
- 2× enlargement against the 512 px original: reconstruction 37.35 dB, Lanczos alone 37.15 dB, pixel doubling
  35.55 dB.
- Upscale-then-downscale (512 → 1024 → 128) scores 44.16 dB vs 43.90 dB direct. That is under 1 dB for 4× the work,
  so the optimiser resizes directly.
- Engines **510 passed / 0 failed**; the other runtime suites and Python 132 OK.
- One older expectation changed on purpose: an A8R8G8B8 DDS halved from sRGB 200/0 now averages to 146 (linear
  light) instead of 100 (byte average).

**fxdecal.ytd "needs 99 MB of graphics memory".**
- A YTD declares, in its RSC7 header, the graphics pages the game must allocate before loading it (page flags; the
  RPF table of contents copies them).
- The port additionally converts BC textures it can't sample (iOS < 16.4 or a GPU without BC support) to RGBA8 /
  ASTC: DXT5 needs 4× its stored size, BC1 2×. Its video memory is limit − 1800 MB, halved when BC is decoded, with
  a 640 MB minimum.
- So the figure follows dimensions, format and mip count, not the archive size. A smaller archive with the same
  textures needs the same memory.
- YTD Studio reduces what the game allocates (fewer, smaller levels, then a repacked page layout with new flags) and
  re-reads the export to confirm the declared size dropped (Sessions 7 and 12).
- Not measured: the port's exact formula for its message. The page-flag size is the only figure the game has before
  loading; this is inferred from the format, not read from the message's code.

**Still not done:** BC7 encoding; YMAP/YTYP/YBN/YCD/YNV/YND/YLD parsing beyond the RSC7 header and identifiers
(inspected and kept, never rewritten); geometry/LOD reduction; anything tested in game.

## Session 14 — "fix Blood of the Fallen fully": what the port's source allows

The port's mod loader (HoopersSkyy gta5-ios-port, MIT, `app/Source/NativeAssets.m`, `EngineHost.c`,
`Scripts/prepare_mod_archives.py`) was read again for routes YTD Studio could use to make blocked blood files load.
- A file inside an archive within an archive (for example a DLC pack's `ptfx.rpf/core_blood.ypt`) is skipped by the
  loader ("inside an archive within an archive; not supported yet").
- The only alternative is to replace the whole inner `ptfx.rpf` as one file inside the pack. That needs the game's own
  `ptfx.rpf`, which is NG/AES-encrypted. YTD Studio has no key and doesn't bypass encryption, and a `ptfx.rpf`
  containing only the mod's file would remove every other effect in it. **Not done.**
- A brand-new file inside a game archive (for example a new `peddamage.rpf` texture) is not supported by the port.
  **Can't be fixed from YTD Studio.**
- OPEN archives (OpenIV's, and the ones YTD Studio writes) are read: the port's AES wrapper skips them.
  Unencrypted (key 0) archives stop the game; YTD Studio never writes those.
- The port's default graphics preset passes `-particleQuality=0`. This is a port setting, not a file setting.
- Fixed: "@" lines in the port's game-file index (files in archives inside archives) were read as replaceable. They
  are now reported as not loaded. Test added; engines 496/0.

**Still not fixed: Blood of the Fallen.** Without the mod's own files and the port's log after installing it, the
cause can't be confirmed. Exact next task: import the real OIV in Black Port runtime with the game-file index, and
read which blood files the plan marks as not loaded.

## Session 13 — memory crashes, export/storage, audio (gun sounds), OIV preview, capability registry

**Merged, not overwritten.** While this session worked, 38 commits by jms1990 landed on the same branch, up to
`eda9c91`. Their CI was failing. They were merged with a normal merge, without force-pushing. Three conflicts
(ImportStager, the optimise loop, Storage Manager totals) were resolved keeping both sides:
- content-addressed staging, plus reuse of the in-use registration;
- `StudioMemory.requireHeadroom` at the start, then the `MemoryGovernor` safe pause per file;
- RAM rows shown in the new Storage Manager.

Root causes of their red CI:
1. A fixed 64 MiB per-resource cap refused a valid 64 MiB resource ("too large to open safely").
   - It is now based on physical RAM (max(64 MiB, min(256 MiB, RAM/28))).
   - On iOS, live headroom narrows it, never below 16 MiB; the governor waits instead of refusing.
2. The streaming ZIP writer stored every member above 4 MB uncompressed, so rebuilt OIVs grew and the optimiser
   discarded them ("rebuilt file was not smaller").
   - Members are now DEFLATE-compressed in bounded chunks through a temporary file.
   - They are stored only when compression doesn't help.
   - Test: an 8 MB member becomes < 1 MB and extracts byte-identical.
3. "External game-effect references" replaced "Data references resolve".
   - Both are now reported: the internal links pass, and the unverifiable external names are a warning.
4. The Black Port texture ceiling now follows the port's video memory (halved when BC is decoded); the test was
   updated to the new model from `ad2b921`.

Contract tests that pinned exact old lines were updated to the stronger behaviour:
- `test_milestone22`: "Saved" only after the size check; the home screen stages without retaining;
- `test_engines_contract`: adaptive cap.

**Crash paths found and fixed (P1).** No device was available, so the reported crash itself was not reproduced. The
code paths that can exhaust memory near export were:
- Storage Manager zipped folders on the main thread;
- Save to Files copied on the main thread and left a copy per attempt;
- MemoryFit held every YTD and every output in RAM;
- several whole-file reads were unmapped;
- "Saved" was shown without checking the destination.

All of these are fixed:
- `ExportPipeline`: hard-link stand-ins, background streaming ZIP with per-member admission, a size check of the
  saved file (NSFileCoordinator), cleanup only after success.
- `MemoryGovernor` and `StudioDiagnostics` (MemoryGovernor.swift):
  - os_proc_available_memory, phys_footprint and the kernel peak;
  - states Normal / Caution / Low / Critical / Safe pause / Recovery;
  - adjustable headroom (default max(150 MB, 15 % of the implied limit));
  - memory-warning purge;
  - a JSONL journal, so the next launch can say whether the last run ended mid-stage;
  - a jetsam (.ips bug_type 298) versus crash (309) parser that never invents a cause.
- `MemoryFit` works one dictionary at a time and stages outputs on disk.
- Swift-Linux: a 96 MB export zipped with resident growth < 48 MB; simulated low memory pauses and resumes
  optimisation; repeated scans of 300 storage entries are stable.

**Storage Manager (P2).**
- 2×2 action grid (Delete / Export / Details / Re-optimise) with icons, one-line labels and 44 pt targets.
- Cards show kind, In use and Possible duplicate.
- Totals show "Not measured" rather than 0.
- Search, sort, Select (bulk delete/export) and a temporary-file review that skips in-use and recent items.
- The same file staged twice is reused; files are listed from metadata only.
- SwiftUI layout was not run on a device: **unverified on iPhone**.

**Black Port (P3/P4).**
- Safety margin (default 10 %); Balanced plans to the budget minus the margin.
- Category floors: blood decals, blood textures, particles, ground, alpha-heavy, other.
- Post-export validation (texture lost, format change, mip chain, transparency) and "no runtime reduction" when
  the estimate didn't drop.
- Blood Effect Dependency Inspector in Mod Lab, with the 8 categories.
- **Blood of the Fallen is diagnosed, not fixed:** splatter and ground decals were not tested in Black Port.

**Gun sounds and audio (P8)** — `AudioOptimizer.swift`, new.
- The AWC layout was read from the public CodeWalker source as format documentation. No code was copied: the
  repository has no licence file.
- GTA ADPCM is IMA ADPCM in 2048-byte blocks (4-byte header, then 4088 samples).
- An unencrypted PC AWC is rebuilt stream by stream, loose, inside OIV/ZIP, or inside RPF archives (also nested):
  - PCM → GTA ADPCM, about 4:1;
  - and/or a lower sample rate (windowed-sinc, band-limited), keeping duration;
  - marker sample offsets are scaled with the rate;
  - peak tables are recomputed from the decoded output;
  - every other chunk and every stream ID is kept;
  - the chunk-index table and alignment are rebuilt.
- These streams are kept byte-for-byte:
  - loop / play-range fields set (meaning not documented);
  - seek table or MIDI chunk;
  - granular / animation / gesture timing (rate kept);
  - encrypted (game key not shipped);
  - multichannel streamed music;
  - big-endian (console).
- Each output is re-parsed by two readers and decoded. Duration and sample counts are checked, and SNR against the
  original when the rate is unchanged. It is used only if it is smaller.
- WAV: 24/32-bit and float → 16-bit and/or a lower rate, keeping the channels. OGG/MP3: inspected only (no
  encoder). REL/dat54/dat151: never modified.
- Presets: Original / Ultra / High / Balanced / Aggressive / Extreme / Custom (rate, codec, size target, decoded
  budget). Set in Settings ▸ Processing ▸ Audio. The default is Original: nothing changes until chosen.
- Weapon Audio Inspector (Mod Lab):
  - codecs, rates, durations, decoded PCM;
  - duplicate or shadowed stream IDs;
  - truncated data;
  - oversized and long streams;
  - encrypted containers;
  - REL/dat151 notes.
- The port's own notes give two non-bitrate causes of audio errors: archives re-saved without encryption, and
  add-on dat151 sounds. The log parser recognises both and says so.
- Swift-Linux evidence:
  - ADPCM round trip > 25 dB SNR;
  - the resampler keeps pitch and suppresses aliasing;
  - a 5-stream weapon bank (gunshot, reload with markers, automatic-fire loop, suppressed with granular data,
    shell already ADPCM) gets the correct treatment per stream;
  - a 40-stream 7.3 MB bank → < 27 %;
  - a gun-sound OIV with WEAPONS_PLAYER.rpf and a dat151 REL: both AWCs rebuilt inside the RPF, archive
    validated, REL and assembly byte-identical, original unchanged.
- **Not tested in Black Port or GTA V.** Whether Black Port decodes ADPCM AWCs from Mods is inferred from the
  port's docs (whole PC audio archives play from Mods), not measured.

**make_mod_rpf.py (P9).**
- YTD Studio never told users to run it. The text comes from the port's in-game graphics-memory warning.
- The script's source isn't public; the forks don't contain it.
- The same outcome (a smaller texture dictionary built from the download, then the mod rebuilt) is done on the
  iPhone by Black Port ▸ Optimise (Session 6/12).
- The log parser now turns that line into the on-device step.
- OIV installation preview (Mod Lab), from assembly.xml and the ZIP directory only, without extracting:
  - name, version and author;
  - file count, additions, replacements (only with the port's game index; otherwise "unknown");
  - deletions and text edits;
  - left out by the port;
  - conflicts, missing sources, unsupported operations;
  - required archives;
  - storage and processing-memory estimates.

**Capability registry (P10).**
- `FormatSupport.table` now carries Read / Inspect / Modify / Optimise / Rebuild / Validate / Install / Export per
  format, including AWC, REL, WAV, OGG, MP3, YND, YLD, XML/meta and ASI/DLL.
- "Confirmed in Black Port" is false for every format.
- `ProcessingManifest` lists every file the engine saw and what happened to it.

**Tests (SWIFT-LINUX, this commit).**
- Engines **495 passed / 0 failed**.
- RPF7 reader, RPF7 editor, BC4/BC5 resampler and DDS export suites pass.
- Python contract tests: 132 OK.
- Fixes found by the new tests:
  - Linux Foundation's `replaceItemAt` fails, so `StudioFiles.replace` is used.
  - The streaming ZIP writer stored large members; they are now DEFLATE-streamed.
  - The Blood FX "Data references resolve" check is kept next to the new external-reference warning.
  - The Blood inspector lists a decal dictionary under its own category.
  - A truncated AWC is named as truncated.
  - A mod's folder name no longer marks every file in it as a weapon sound.
  - The macOS CI run found that reads in the ZIP writer, RPF writer and SHA-256 fallback were autoreleased per member
    on Darwin: a 96 MB export grew phys_footprint by about 190 MB. Each chunk is now read inside its own
    autorelease pool. Linux has no autorelease, so it could not show this.
- Test fixtures corrected:
  - an AWC stores its rate in 16 bits, so 64 kHz is the AWC case and 96 kHz is tested with WAV;
  - the blood fixture has 8 textures, not 9.
- iOS build: CI run 50217241165 (macOS, Xcode) passed. The macOS swiftc engine tests ran 495/0. It produced the
  unsigned IPA artifact `YTDStudio-LiveContainer-IPA` (IPA SHA-256 8361dbc4…386b, ZIP integrity checked).
  The IPA was not installed or launched on an iPhone or in LiveContainer, and nothing was run in Black Port.

**Not done (honest scope).**
- YDR/YDD/YFT geometry or LOD optimisation, YCD/YNV/YBN editing and REL hash resolution are not done. These formats
  are inspected and kept, never rewritten.
- Multichannel/streamed AWC rebuild and Vorbis/MP3 encoding are not done.
- Applying OIV installs to a PC-style game folder (OIVInstaller exists, but the iOS workflow hands the optimised OIV
  to the port's own installer).
- Only 10 named processing stages exist, not 14.

## Session 12 — Black Port GTA V iOS runtime memory model; Blood of the Fallen dependency diagnostics

**Naming.** No project called "Black Port" for GTA V could be found online (the only "black-ios" port found is
of the 2006 game *Black*). The "Black Port GTA V — iOS Runtime" target therefore follows the GTA V iOS port's
published MIT source (forks HoopersSkyy/Amiruddin9 of gta5-ios-port, read only). Every setting is adjustable
and can be calibrated from the port's own log. If "Black Port" is a different build, its numbers must be
checked against its log.

Memory kept apart (`BlackPortRuntime.swift`):
- device hardware: `DeviceProfile`;
- the game's memory limit: `os_proc_available_memory + footprint`, or the port's Memory cap, editable by the user;
- the game's own reserve: 1800 MB (`EngineHost.c`);
- engine video memory: limit − 1800, halved when BC textures are decoded, minimum 640;
- YTD Studio's own memory: not counted;
- the mod's estimated memory, as five figures: archive storage, CPU conversion peak, GPU textures,
  temporary load memory (N loads at once), and peak = resident + loads.

The game's memory is never read. These are estimates from the port's rules, not measurements.

| Port rule (port source) | Model | Evidence |
|---|---|---|
| GPU reads BC only on iOS 16.4+ with `supportsBCTextureCompression` (`MRShaders.mm`) | `gpuReadsBC` toggle (device default) | SWIFT-LINUX |
| When BC isn't read natively: BC2/3/7 → RGBA8, BC4 → R8, BC5 → RG8, BC1 → ASTC 4×4 (16 B per block) | `BlackPortMemoryModel.cost` | SWIFT-LINUX (DXT5 4×, BC1 2×, BC4/5 2×) |
| Largest mip skipped at ≥ 512² (≥ 2 mips, not A8) when decoded; Lite skips above 128² (`MRRenderer.mm`) | `bigMipSkipSide`, `lite` | SWIFT-LINUX |
| Decode copy + upload copy of a level | transient = 2 × the largest level | model only |

**Presets** (`BlackPortPreset`):
- Ultra / High / Balanced / Aggressive / Extreme take 40 / 25 / 15 / 8 / 4 % of the texture headroom (limit − 1800 MB). These shares are YTD Studio's choice and are shown in the UI.
- Custom sets the budget in MB.

**Planner** (`BlackPortPlanner`):
- Halves the texture with the largest GPU cost first.
- Drops whole top mip levels; single-level textures are resampled.
- Formats, alpha and mip chains are kept.
- Non-blood textures are reduced first.
- Blood, decal and wound textures never go below 256 px, particles below 128 px, others below 64 px.
- A texture with a cap of 0 ("keep") is never reduced.

**Optimizer** (`BlackPortOptimizer`):
- Exports through `IOSPortCompatibility.makeReady` (verification, the 16 MB rule, header fixes).
- Re-profiles the export, re-estimates it, and tightens again, up to 3 passes.
- If the budget is still not met, it says so and lists the responsible files.

Blood (`BlackPortDiagnostics.swift`):
- `PortOIVResolver` reads how the port's installer (`NativeOIV.m`, `NativeAssets.m`) treats each OIV operation:
  - left out: `<delete>`, edits inside archives, archive within an archive, and new files inside archives (when the game file index is imported);
  - must replace an existing game file: files one archive deep;
  - loads: loose files and add-on packs.
- `IOSPortCompatibility.check` now includes these findings for .oiv files.
- `BloodChainAnalyzer` sorts files into four roles: wounds (ped damage), splatter particles (.ypt), ground decals and effect data.
  - For each asset it reports: its game path, install status, references in both directions, transparency, GPU and peak memory, and its validation state.
  - Validation states: valid, missing, invalid, not loaded by the port (≥ 16 MB inside an archive, or left out).
  - Against an export, a texture that has disappeared is reported as missing, and lost transparency as invalid.
  - It also notes the port's `-particleQuality=0` presets as a hypothesis for wounds showing without splatter. **Not verified in the game.**
- `PortLogParser` reads the port's log, a pasted error, or a screenshot (OCR with Vision on iOS):
  - memory cap, video memory and BC support, which calibrate the runtime;
  - files the log says were left out or are over 16 MB;
  - version problems, "needs N MB" messages and out-of-memory lines.
  - `caps(for:)` halves only the textures of the blamed files once more, never below their floor; every other file keeps its caps.

**Blood of the Fallen is NOT marked fixed.** The user's mod files were not available. The likely causes are diagnosed with evidence from the port's source, but none is confirmed:
- splatter `.ypt` files nested in archives or ≥ 16 MB;
- new files inside archives;
- particle quality 0.

Run the new screen on the real OIV, then check the result in the game.

UI: `BlackPortView` (hub button "Black Port runtime: memory budget & blood FX"):
- runtime settings, preset, and the five figures (original and export);
- the blood chain and the OIV install plan;
- optimise; the compatibility checks (structurally validated / within budget by estimate / tested in game / confirmed working; the last two are set by the user only);
- log, crash or screenshot import with targeted re-optimisation, and a shareable report.

Not run on a device.

Tests (SWIFT-LINUX): engines **392 passed / 0 failed** (+39). Fixture: an OIV with a 6-texture transparent fxdecal.ytd, a 1024² wound dictionary, a .ypt, bloodfx.dat, nested and DLC particles, and a delete.
- Balanced brings the estimated peak from 121.2 MB to 59.4 MB (60 MB budget); Aggressive to 15.5 MB (32 MB budget). The exports differ.
- GPU memory goes from 25.4 MB to 10.2 MB (DXT5 decoded), and the archive is smaller.
- All decal textures are kept, at 256 px or more, with alpha formats.
- With an impossible 2 MB budget, the result is reported as over budget, with the responsible files.
- Covered: the resolver cases, the missing / invalid / 20 MB-particle validations, the log parser with targeted caps, and an estimate inside a nested RPF.
- RPF7 reader, RPF7 editor, BC4/BC5 and DDS export pass; Python 124 OK.

## Session 11 — GTA V iOS port compatibility; RPF7 header byte-order correction

**make_mod_rpf.py was not found.** The upstream port repo (kevinerikjs/gta5-ios-port) and its git.qilk.de mirror
are gone (404 / no DNS). The public MIT forks HoopersSkyy/gta5-ios-port (fa30e53) and Amiruddin9/gta5-ios-port
(5872441) contain the port's mod loader but no make_mod_rpf.py or `import-oiv`. Rules were re-implemented from
that source (no code copied; attribution in `ThirdPartyNotices.txt`). The forks were read, never executed.

| Port rule (port source) | YTD Studio | Evidence |
|---|---|---|
| Resource versions: yft 162, ydr/ydd 165, ytd 13; Enhanced (171/159/159/5) stops the game (`NativeAssets.m`) | `IOSPortRules.versionProblem`, loose RSC7 + inside NONE/OPEN RPF tables, nested to depth 4 | SWIFT-LINUX |
| Resources served from Mods inside archives must be < 0xFFFFFF bytes (16 MB) (`NativeAssets.m`) | flagged; `makeReady` re-optimises with 2048/1024/512/256 px per-file limits, re-measured each pass | SWIFT-LINUX (21.4 MB → under 16 MB in 2 passes) |
| NONE archive tables: "Unencrypted archives no longer supported"; OPEN is left alone (`docs/MODS.md`, `prepare_mod_archives.py`) | flagged; marker → OPEN in the export (4 bytes, nested stored archives too), re-validated | SWIFT-LINUX |
| Archive inside an archive (e.g. a car in a DLC pack's vehicles.rpf) is left out | flagged (path rules = port's `modTranslate`/`isGameLocation`) | SWIFT-LINUX |
| PC-only files (gameconfig.xml, dlclist.xml, heapsizes.xml, extratitleupdatedata.meta), loaders, .NET / RAGE Plugin Hook DLLs, .7z, ZIP64 .oiv, non-deflate members | reported (never deleted from the mod) | SWIFT-LINUX |
UI: `IOSPortView` (hub button "GTA V iOS Port"): check, "Fix and optimise", re-check, Save to Files, install steps from docs/MODS.md. Not run on the port or a device.

**Correction: "7FPR" is GTA V's real header.** CodeWalker (MIT, `RpfFile.cs`: "GTAV should be 0x52504637") and the
port's loader both require the integer 0x52504637, i.e. bytes `37 46 50 52` = "7FPR". Sessions 2–3 called that a
"byte-swapped producer bug" and made it opt-in; the user's `_ios_car_textures.rpf` was in fact in the game's format.
Fixed: `UniversalModEngine.Options` / `RPFTexturePipeline.Options` / Settings open 7FPR by default;
`RPF7ArchiveReader` accepts both; `RPF7ArchiveWriter` (Mod Projects, Graphics Memory repack) now writes "7FPR"
(it wrote "RPF7", which CodeWalker refuses); RPF pipeline view offers writing "7FPR" for "RPF7"-byte inputs; the iOS
port check fixes "RPF7"-byte headers. The low-level `RPF7ArchiveEditor` still needs `allowSwappedMagic: true`
explicitly (its tests and enum names are unchanged).

Tests: engines 353 passed / 0 failed (new: 19 iOS-port + writer-header checks); RPF7 reader, RPF7 editor,
BC4/BC5, DDS export pass; Python 124 OK.

## Session 10 — storage, device detection, advanced controls, stages, more formats

**Storage (was: every Mod Optimizer import and its output stayed in Application Support forever).**
| Behaviour | Where | Evidence |
|---|---|---|
| Storage policy, default *Temporary processing only*; also keep imports / keep exports only / ask each time | `StudioStorage.swift` (`StoragePolicy`), Storage Manager | SWIFT-LINUX |
| Imported copy released on Close / New project per policy; "ask" shows Keep / Delete; "Delete imported mod from the app now" button | `ModOptimizerView` | code path |
| Analyzer, Mod Lab and Advanced Controls delete the copies they staged when they close (a folder is read in place, never copied) | `ModAnalyzerView`, `ModLabView`, `WorkstationViews` | code path |
| Exports go to `Application Support/YTDStudio/Exports/<id>/` and are deleted only after a confirmed Save to Files under the temporary policy, or by the user | `StudioStorage.makeExportDirectory`, `SaveToFilesButton(onSaved:)` | SWIFT-LINUX |
| Scratch folders: registered while a job uses them; deleted after each job; at launch, leftovers older than 2 min are deleted (crash recovery) | `ActiveWorkRegistry`, `StudioStorage.cleanAbandoned` | SWIFT-LINUX |
| Mod Storage Manager: imported mods, exports awaiting action, staged files, temporary data, sizes, app total, free space; Delete (confirmed), Export to Files, Details, Re-optimise, delete all temporary data, delete everything | `WorkstationViews.swift` | IOS-BUILD pending |

**Device.** `DeviceProfile` reads the model identifier (uname / simulator), RAM, memory this process may still
allocate (`os_proc_available_memory`), free storage, CPU cores, GPU name/family and native BC support (Metal),
Low Power Mode, thermal state and screen. The identifier table only names the device (iPhone 11 … iPhone 17 /
iPhone Air); presets come from the measured figures. Seven presets (Ultra … Extreme + Custom), each with target,
mip/format policy, exact example arithmetic, quality and processing trade-offs; budgets are a stated rule, not a
game measurement.

**Controls.** Continuous logarithmic sliders (optional snap on release) for maximum size, minimum size, every
texture role (diffuse/normal/specular/decal) and every category (blood, vehicles, characters, world, weapons,
effects, other); continuous percent scale (lands on the largest halving step ≤ target, shown live); undo/redo;
reset to the device recommendation; preview on a mod with per-texture before/after rows; per-file and
per-texture overrides used by the Optimise button there.

**Engine.** `TextureReductionPolicy.scalePercent`, role limits, `nameCaps`; `Options.fileMaxEdge`,
`textureOverrides`, `onStage` (10 stages); `ModFileReport.texturePlan`; `TextureUseCategory.effects`;
signatures for RSC5 (GTA IV wtd/wdr/wft/wbd/wbn/wpl), RPF2/3/6, GXT2, AWC.

Not done: the OIV lower-resolution workflow was already in the engine (Session 6, `TextureAlternativeIndex`);
nothing about `make_mod_rpf.py` beyond that is claimed (the script is not available to inspect). GTA IV formats,
GXT/GXT2, YND/YLD are recognised only. Pause/resume, unused-asset detection, mip generation, in-game testing.
Tests: engine runtime **334 passed, 0 failed** (40 new); other runtime suites pass; Python 124 OK.

## Session 9 — mod intelligence, Blood FX validation, repair center, live progress

**Blood of the Fallen: what is and is not known.** No new root cause was found beyond the five from Session 8:
the original download was not available, so nothing about its exact files can be claimed. What was added makes
the remaining candidate causes *visible* instead of guessed:
- A second blood mod installed over or under it (Blood & Gore, etc.): the Compatibility Center reports a game
  file shipped by two mods with different contents, plus a *mixed blood chain* warning when one mod replaces
  only part of what another replaces (e.g. its fxdecal.ytd but not the other's decals.dat).
- An fxdecal.ytd above the graphics-memory budget: Blood FX ▸ Graphics memory **fails** and offers
  Repair ▸ Fit to budget (verified export).
- Decals that lost transparency, decals in an alpha-less format, damaged/unopenable files, missing OIV sources.

| Added | Where | Evidence |
|---|---|---|
| `ModIntelligence` (Foundation): 20 mod categories with the rule each applies, format support table (12 formats), dependency graph by literal names (data → texture, data → particle effect, model/particle → external texture, OIV installs), diagnostics with what / why / asset / automatic repair / needs-you, cross-mod conflicts, Blood FX validation (8 checks, "verified in game" always *not applicable*), verified repairs (lossless page repack, fit to budget) | `YTDPocketViewer/ModIntelligence.swift` | SWIFT-LINUX |
| Deep profiles: words of text data files, printable identifiers of inflated RSC7 resources, resource version (only when requested, so export verification is unchanged) | `ModIntegrity.profile(deep:)` | SWIFT-LINUX |
| Mod Lab screen: Blood FX, Repair, Compatibility, Dependencies, Formats; multi-mod import; repairs save to Files | `ModLabView.swift`, home screen button | IOS-BUILD (run 49989154274) |
| "Measured so far 0 KB → 0 KB" fixed: the engine reports every inner file as soon as it is measured (`Options.onItem`); the run screen adds the files inside the mod in progress and the declared graphics memory before → after | `UniversalModEngine`, `ModOptimizerCore.LiveItem`, `ModOptimizerView` | SWIFT-LINUX (engine), IOS-BUILD (UI) |
| Cancel now reaches the engine (it used to stop only between top-level files) | `ModOptimizerCore.processOne(cancel:)` | code path |
| Texture scale 100 / 50 / 25 / 12.5 % relative to each texture's own size; presets Original / Automatic / Quality first / Maximum compression (they only set the stored settings) | `TextureReductionPolicy.scaleSteps`, Settings ▸ Processing | SWIFT-LINUX |

Not offered, on purpose: 75 % scale (GTA mip levels halve; a 75 % texture needs every level re-encoded),
"unused asset" detection (the game refers to assets by name from files that are not in the mod), mip generation
(no block encoder), pause/resume (cancel + re-run is what is safe), in-game verification.

Tests: engine runtime **294 passed, 0 failed** (29 new: graph edges, Blood FX pass/fail, budget failure is not
reported as success, repair re-verified on the export, original byte-identical, lossless repack 64 → 32 MB
declared with identical texture bytes, cross-mod conflict, opaque-decal detection, 50/25 % scale, live items);
Python 124 OK.

## Session 8 — Blood of the Fallen: no blood after optimisation (root-cause report)
The original mods were not provided; everything below uses original synthetic fixtures (blood splats encoded as real
DXT5/DXT1 alpha, a decal data file, a particle dictionary, an Uninstall folder). The format facts come from
CodeWalker (MIT) `ResourceBuilder.cs` / `RpfFile.cs` / `Texture.cs` and ragekit (MIT) `docs/resources.md`,
read from GitHub.

| # | Identified problem | Evidence | Stage / files | Repair | Regression test |
|---|---|---|---|---|---|
| 1 | The iOS port switches the mod off when fxdecal.ytd declares too much graphics memory ("Realistic Blood FX is switched off: … needs … MB") → no blood at all. Builds before 081ea4f never lowered the declared size. | The user's in-game message; `reduceTextures` left the page flags unchanged (Session 7). | `YTDMipOptimizer.reduceTextures`, RPF writer/editor copying the flags | Session 7 repack; budgets judged on the declared size | "1024 px limit: 32 → 8 MB", "OIV …", "RPF table of contents …" |
| 2 | The 081ea4f repack rewrote the page flags but not the resource's **page map** (root + 8: 16 + 8 per page; counts at bytes 8/9, or 0/1 in tool-written files). Flags and map disagreed: a resource the game may refuse to load. | ragekit: "its counts (bytes 8 and 9) equal the flags'"; checked on 4 of the 5 sample resources (bytes 8/9) and michael_de_santa.ytd (bytes 0/1). | `repackGraphics` | The count is updated; never more graphics pages than the original (the map has no more slots); no repack when the map is not recognised | "page map counts match", "real … page map still consistent", "no recognisable page map … unchanged" |
| 3 | The repack could write the single-page ×8…×1 page classes and ignored the 128-page limit. | CodeWalker's writer (AssignPositions2) uses only ×16…×256; ragekit: ≤128 pages, no page under 8 KB | `RSC7PageLayout.pack` | Only ×16…×256 written; page limit enforced; ragekit's three page-opening strategies, fewest bytes then pages | packer tests, "page limit respected" |
| 4 | The "lower-resolution copy" rule accepted ANY smaller fxdecal.ytd with the same texture names, including an Uninstall/vanilla backup shipped in the download, which silently removes the mod's look. | `TextureAlternativeIndex.alternative` only compared names and size. | `GraphicsBudget.swift` | Refused: uninstall/original/vanilla/backup/default folders; must be labelled low/lite/1K/2K…, same transparency per texture, not larger, same aspect | "uninstall/vanilla copy is refused …" |
| 5 | Nothing checked that an exported mod still did what it did before: only structure was re-parsed. | — | whole pipeline | `ModIntegrity.swift`: functionality profile before, profile of the export reopened from scratch, levels 1–4; failing files restored and the mod rebuilt (≤2 passes), else nothing exported | "broken exports are detected", "automatic repair" |
Ruled out with evidence: the DXT1/DXT5 block resampler (a 1024 → 512 resample keeps the transparent area 70% → 70% and the red
90 → 92); the texture header fields (CodeWalker's DDS import sets exactly the fields we change); OIV assembly.xml and
data files (byte-identical).
Not verified: the real Blood of the Fallen / Blood & Gore files; in-game rendering (level 5); BC7/BC5 decoded checks.

Tests (SWIFT-LINUX): engine runtime **265 passed, 0 failed**; Python 124 OK.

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
  mipmap generation for block formats beyond halving, encrypted / multichannel AWC rebuild, Vorbis/MP3 encoding,
  NG/AES-encrypted RPF members, YDR/YFT geometry optimisation. These are reported, never claimed.
- **Device / game:** no iPhone or GTA V available; LiveContainer install/launch and in-game loading unverified.
- No real AWC, real embedded-texture YDR/YFT, or the user's `_ios_car_textures.rpf` were available.

## Exact next task
00000. Blood of the Fallen "needs 99 MB": open **Black Port runtime** and import the original OIV.
       - Tap Optimise (Balanced) and install the export.
       - When the game refuses fxdecal.ytd, paste the message (or a screenshot) under Game testing feedback and tap
         "Re-optimise only the files the log blames". This records the refusal: the per-file limit becomes half the
         refused figure, calibrated against that export.
       - Install the new export. Repeat if the port names a new, smaller figure; each refusal halves the target.
       - Share the "Every texture, before → after" list and the port's last message.
       - Then tap "Check & package … for the Mods folder", save the package to Files and move its folder into
         GTA V Port › Mods. Report every file whose status the port contradicts.
0000. Gun sounds: in Settings ▸ Processing ▸ Audio choose **High** (ADPCM, rates kept).
      - Optimise the gun-sound mod and put the export in the port's Mods folder. Fire each weapon.
      - If a sound is silent or the log shows an audio error, open Mod Lab ▸ Weapon Audio Inspector on the
        original, and share the port's log lines.
      - Check the log first for "Unencrypted archives no longer supported" or "Failed to find …dat151": both are
        install/runtime causes, not bitrate.
      - Then try Balanced (32 kHz) only if High works.
000. Open "Black Port runtime", import the real Blood of the Fallen OIV, and read the blood chain and the install plan.
     - Look for any splatter or decal asset marked "Left out" or "Not loaded".
     - Choose Balanced, then optimise, save and install it.
     - Play until blood appears, then import the port's log (or a screenshot) and use "Re-optimise only the files the log blames" if it names files.
     - Then test with the port's Quality preset (particleQuality=1) to confirm or rule out the particle-quality hypothesis.
     - Record the outcome with the "Tested in game" / "Confirmed working" toggles.
00. For the GTA V iOS port: open "GTA V iOS Port", import the mod, tap "Fix and optimise", save the .zip/.oiv and
   install it with the port's Settings › Mods › Install a mod…. Read the port's log (Settings › This device) for
   "Mods: … ignored" lines and report any that YTD Studio's check did not predict.
0. Open Mod Lab, import Blood of the Fallen together with any other blood mod you have installed, and read
   Blood FX + Compatibility. A failed check or a blood-chain conflict is the first thing to fix.
1. If the latest Actions run fails, read "Show first compiler errors" / `YTDStudio-build-logs`, fix in
   `YTDStudio_iOS/`, `python3 scripts/source_archive.py pack`, commit, push, repeat.
2. Run Mod Optimizer on the user's Blood of the Fallen OIV with a Blood & decals limit (e.g. 1024 px). Record
   "Graphics memory the game allocates" before → after and the number the game reports after installing; if the
   game's number does not follow the page-flag figure, capture the installed fxdecal.ytd for analysis.
3. On success download `YTDStudio-LiveContainer-IPA` (IPA + `.sha256` + build info), install on the iPhone Air,
   run the Mod Analyzer on `SampleFiles/YTD_Studio_Import_Test.zip` and on the real `_ios_car_textures.rpf`
   (7FPR is now opened by default), record texture format codes and memory (Xcode/Instruments).
