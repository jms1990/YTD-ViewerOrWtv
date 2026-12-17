# YTD Studio — Implementation Status

Read this first in every session; update it after meaningful work. Phase 1–3 history is kept in
`YTDStudio_iOS/IMPLEMENTATION_STATUS.md`.

**Evidence levels.** `PY` = Python reference test. `SWIFT-LINUX` = compiled with swiftc 6.0.3 on Linux and run
by `Tests/*.sh` against real sample files. `CI-MACOS` = compiled/run on the macOS GitHub runner.
`IOS-BUILD` = part of a successful Xcode iOS build. `DEVICE` = run on an iPhone. `GAME` = loaded in GTA V.
Nothing in this file has reached `IOS-BUILD`, `DEVICE` or `GAME` yet (see "Blockers").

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
- **GitHub write access:** this session had no connected GitHub account (add_repo failed; GitHub MCP could
  not connect). The repo was cloned read-only; nothing was pushed, no Actions run was started, no IPA exists.
- **iOS build:** needs macOS/Xcode (the workflow). SwiftUI files changed this session are unverified.
- **Device / game:** no iPhone or GTA V available; LiveContainer install/launch and in-game loading unverified.
- No real AWC, real embedded-texture YDR/YFT, or the user's `_ios_car_textures.rpf` were available.

## Exact next task
1. Push `claude/complete-ytd-studio` and open a PR; the push triggers "Build YTD Studio IPA".
2. If it fails, read the "Show first compiler errors" step and the `YTDStudio-build-logs` artifact; fix the first
   error in `YTDStudio_iOS/`, run `python3 scripts/source_archive.py pack`, commit, push, repeat.
3. On success download `YTDStudio-LiveContainer-IPA` (IPA + `.sha256` + build info), install on the iPhone Air,
   run the Mod Analyzer on `SampleFiles/YTD_Studio_Import_Test.zip` and on the real `_ios_car_textures.rpf`
   (enable 7FPR in Settings ▸ Processing), record texture format codes and memory (Xcode/Instruments).
