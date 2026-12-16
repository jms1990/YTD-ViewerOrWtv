# IMPLEMENTATION_STATUS.md (Phase 1–3 history)

> Superseded by the repository-root `IMPLEMENTATION_STATUS.md` (Session 4 onward). Kept unchanged below as history.
Read this first in every session. Update it after every phase. A feature is only "Completed" if implemented AND tested; the evidence level is stated for each.

Evidence levels: **TESTED-PY** = passes in the Python reference suite run in the sandbox. **WRITTEN-UNBUILT** = Swift written but never compiled. **TESTED-SWIFT** = compiled with Swift 6.0.3 on Linux and run (not yet on iOS/macOS). **NEEDS-GAME** = requires loading in real GTA V.

## Environment facts (Session 1)
- Repo had no `.git` directory; a local git repo was initialised in Session 1. **No push to GitHub was possible** (no credentials in the sandbox). Push manually: `git remote add origin <url> && git push -u origin main`.
- Sandbox is Linux with Python 3.12 and gcc. **Session 2: a Swift 6.0.3 Linux toolchain was obtained** from the SwiftWasm GitHub release (`swift-wasm-6.0.3-RELEASE-ubuntu22.04_x86_64.tar.gz`, native x86_64 Linux + Foundation; unpack, then `export PATH=<dir>/usr/bin:$PATH`). It builds Foundation-only files; SwiftUI/UIKit files and `xcodebuild` still cannot be built here. CI (`.github/workflows/build-livecontainer-ipa.yml`, macos-15) is the first place Swift compiles; it now also runs `Tests/test_rpf7_editor_runtime.sh`.
- Workflow: prove format logic in `Tools/*.py` (executable spec + tests), then port to Swift with a matching runtime test.

## Existing (pre-session) capabilities, unchanged
YTD (RSC7 v13) parse/DXT1 replace/mip optimize; DDS preview; ZIP/7Z/RAR/TAR etc. via libarchive; RPF7 read-only reader + new-archive writer; OIV as ZIP only; text/hex editors; OBJ workshop. See FORMAT_CAPABILITIES.md.

## Phase 1 — RPF archive engine
| Capability | Python reference | Swift (`RPF7ArchiveEditor.swift`) |
|---|---|---|
| Open NONE/OPEN TOC, directory tree, strict validation | TESTED-PY | TESTED-SWIFT |
| Browse / find by extension (e.g. all `.ytd`) | TESTED-PY | TESTED-SWIFT |
| Extract file (stored, raw-DEFLATE, RSC7 resource) | TESTED-PY | TESTED-SWIFT |
| Extract directory (traversal-safe) | TESTED-PY | TESTED-SWIFT |
| Replace (keeps kind + compression mode; refuses type change) | TESTED-PY | TESTED-SWIFT |
| Insert (auto-creates dirs, optional DEFLATE, falls back to stored if not smaller) | TESTED-PY | TESTED-SWIFT |
| Delete (refuses root; non-empty dir needs recursive) | TESTED-PY | TESTED-SWIFT |
| Rebuild: 512-byte alignment, recomputed offsets/name table, untouched members byte-identical, atomic write, never overwrites | TESTED-PY | TESTED-SWIFT |
| Large resources (>=0xFFFFFF) sentinel write/read | TESTED-PY (17 MiB) | TESTED-SWIFT |
| Streaming I/O, bounded memory | TESTED-PY: 320 MiB archive rebuilt+extracted, RSS growth ~2 MB | TESTED-SWIFT on a 15 MB real archive: peak RSS ~65 MB incl. test-harness copies |
| Progress + cancellation | n/a | WRITTEN-UNBUILT (closure returns false to cancel) |
| Nested RPF edit (extract inner, edit, replace in outer, rebuild) | TESTED-PY | manual via extract/replace (no helper yet) |
| Independent archive validator (ranges, overlap, alignment, deflate size) | TESTED-PY | **not ported** |
| Encrypted (AES/NG) TOC | refused by design | refused by design |
| Per-file-encrypted members | preserved raw, never extracted | same |

### Tests (Session 1)
`python3 -m unittest discover -s Tests` -> 108 tests OK (18 new in `Tests/test_rpf7_editor.py`): fixture browse/extract, byte-for-byte no-op rebuild, replace/insert/delete round-trips, nested RPF, 11 corrupted-header cases + cycle + orphan entries, damaged deflate detection, failed-rebuild cleanup, 320 MiB memory test, real YTD page-flag/inflate cross-check, real character samples (.ytd/.ydr/.ybn/.ytyp) round-trip as members.

### Known limitations / bugs
- Swift editor compiled and passed `Tests/test_rpf7_editor_runtime.sh` on Linux (Session 2). Not yet built for iOS or macOS; SwiftUI parts of the app are unbuilt.
- Raw DEFLATE has no checksum: a flipped literal in a compressed member is undetectable by structure; only size/structure errors are caught.
- New/changed directories keep insertion order (original order preserved, new entries appended). Real GTA V archives are normally name-sorted; the game's tolerance is **NEEDS-GAME**.
- Swift compression of new binaries loads the input in RAM (capped at 64 MiB, larger inputs are stored uncompressed). Compressed-member extraction in Swift inflates in RAM (<16 MiB compressed field).
- No UI wiring yet: the editor is not reachable from the app. Existing `ModProjectWorkspaceView` still uses the new-archive-only writer.
- Real GTA V `.rpf` files (typically AES/NG encrypted) are refused; only unencrypted/OPEN archives (e.g. OpenIV-exported or mod-built) work. No real game archive was available for testing.
- Output not loaded in GTA V: all of it is **NEEDS-GAME**.

### Session 2: real-file test (`_ios_car_textures.rpf`, 15.26 MB, supplied by user, not committed, not wired into the app)
- Outer archive: `mod.json` + `x64/mods/ios_car_textures_assets.rpf`. Inner archive: one resource, `vehshare.ytd` (15.26 MB stored, ~54 MB of textures; `mod.json` says `"etc": true`).
- **Both archives have the magic bytes `7FPR` instead of `RPF7`** (byte-swapped). Everything else in the headers is valid. A spec-compliant reader (this app's, OpenIV, the game) refuses them; the editor correctly reports "Not an RPF7 archive". With the 4 magic bytes patched in a temp copy: both parse, validate clean, `vehshare.ytd` inflates to exactly the size its page flags describe (56,639,488 bytes), and replace -> rebuild -> nested re-insert -> rebuild leaves `vehshare.ytd` and `mod.json` byte-identical. Swift and Python outputs are byte-for-byte identical.
- The producer of this file should write `RPF7` (bytes 52 50 46 37). Open question for the user: whether to add an opt-in "repair magic" import path for such files.
- Not tested: whether GTA V (iOS port) loads this archive; what the YTD's `etc` (ETC-compressed?) texture formats mean for the existing DXT1-only YTD optimizer.

## Phase 2 (Session 3) — RPF -> YTD -> optimize -> rebuild pipeline, wired into the app
Environment this session: **no Swift toolchain, no network (SwiftWasm download refused, 403), no GitHub account linked** (no push, no CI run). So every Swift change below is **WRITTEN-UNBUILT**; logic is proven in the Python reference (TESTED-PY). `_ios_car_textures.rpf` was **not available**; its structure was reproduced synthetically.

### Already in place before this session
RPF7ArchiveEditor (Swift, TESTED-SWIFT on Linux), YTD parser + mip-drop reducer (`YTDMipOptimizer.swift`), import staging, Save to Files export, Python references.

### Changed
| Item | Python | Swift |
|---|---|---|
| `7FPR` magic: diagnosed, opt-in only, full TOC still validated strictly; rebuild keeps the source variant unless the user picks standard `RPF7` | TESTED-PY | WRITTEN-UNBUILT (`MagicVariant`, `diagnoseMagic`, `rebuild(to:magic:)`); runtime checks added to `Tests/test_rpf7_editor_runtime.sh` (runs in CI) |
| Archive validator (alignment, overlap, EOF, resource size field, DEFLATE inflate+size) | TESTED-PY (`rpf7_engine.validate`, resource checks added) | WRITTEN-UNBUILT `RPF7ArchiveValidator` |
| Recursive pipeline: open outer -> nested `.rpf` (depth <= 4) -> `.ytd` resources -> parse -> per-texture plan -> reduce -> replace -> rebuild inner -> replace in outer -> rebuild outer -> validate each -> source SHA-256 re-checked | TESTED-PY `Tools/rpf_texture_pipeline.py` | WRITTEN-UNBUILT `RPFTexturePipeline.swift` |
| Per-texture selection (`TextureReductionPolicy.skip`, reason "not selected") | TESTED-PY | WRITTEN-UNBUILT |
| UI: "Optimize YTD textures (incl. nested RPFs)" button in the RPF import workspace -> `RPFPipelineView` (7FPR decision, quality profile 2048/1024/512, texture list with format/size/mips/eligibility/estimate, select all/none per YTD, progress, cancel, measured before/after, Save to Files, Share). Output: `Documents/RPF Optimized/<name>_optimized.rpf`. Both files added to the Xcode target. | contract tests only | WRITTEN-UNBUILT |

### 7FPR diagnosis
The bytes `37 46 50 52` are the integer 0x52504637 written little-endian, i.e. the producer stored the magic as a big-endian integer: a byte-order bug in the header only (Session 2 showed the rest of both archives is valid). Handling: never auto-accepted, never patched in place. The pipeline reads the original as-is (no repair copy needed because nothing is rewritten in it) and writes a new file. By default the output keeps `7FPR`, because the loader the mod targets may require it (unknown, **NEEDS-GAME**); writing `RPF7` is an explicit toggle.

### Tests run (Python, this sandbox): `python3 -m unittest discover -s Tests` -> **118 OK** (10 new in `Tests/test_rpf_texture_pipeline.py`)
Synthetic mod with the real structure (outer `mod.json` + `x64/mods/ios_car_textures_assets.rpf`, inner `vehshare.ytd` = real 512x512 DXT5 sample), standard and `7FPR` variants:
- 7FPR refused without opt-in; `7FPR` + corrupted header is still rejected.
- Full A-N workflow: reduce 512->256 (8->7 mips); both archives rebuilt and validate clean; reopened inner YTD has the planned dimensions and surviving mips byte-identical; `mod.json` byte-identical; source SHA-256 unchanged; magic preserved by default, normalised only when asked (inner keeps its own).
- Unsupported format (texture relabelled with FourCC `ETC1`) and a loose `notes.txt`: preserved byte-identical, reported "unsupported format".
- Nothing eligible -> no output written. Empty selection -> nothing changed.
- Contract tests: new Swift files in the target, workspace presents `RPFPipelineView`, opt-in magic and post-rebuild validation present.

### YTD texture formats
- **Reduced by mip-drop (no re-encode, alpha and normal-map data untouched):** DXT1/BC1, DXT3/BC2, DXT5/BC3, ATI1/BC4, ATI2/BC5, BC7, 32/16/8-bit uncompressed (codes 21,22,31,32,23-26,51,28,50). Requires a mip chain whose computed size matches storage; textures without mips are only re-encoded for DXT1/DXT5/BC4/BC5 with the existing opt-in resampler (lossy, not used by this pipeline's default policy).
- **Preserved unchanged:** ETC of any kind, cube/volume, shared storage, unknown codes. ETC: the actual format codes inside `vehshare.ytd` were never seen (file unavailable), so the block layout cannot be confirmed; guessing could corrupt textures. The texture list shows the raw code (`Unknown (0x........)`) so it can be read from the device.
- Not implemented: format conversion (e.g. BC7->BC1), mip generation for mip-less textures (beyond the existing resampler), YTD v13-only parser (other versions preserved).

### Memory / performance
Not measured on device. Expectation from code: archives stream in 1 MiB chunks; each YTD is processed alone, but `YTDDocument` holds the file, its inflated resource (~57 MB for `vehshare.ytd`), a patched copy and a re-parse, so peak is roughly 4-5x the inflated YTD (~250 MB). Fine on recent iPhones; risky on 3 GB devices.

### iOS build: NOT VERIFIED
No compiler and no CI this session. Expect possible compile errors in the three new/changed Swift files; fix them from the first CI log.

## Remaining Phase 2 tasks
1. Push and run CI; fix any compile errors in `RPFTexturePipeline.swift`, `RPFPipelineView.swift`, editor changes; confirm `test_rpf7_editor_runtime.sh` passes on macOS.
2. Run the real `_ios_car_textures.rpf` through the app on a device; record texture format codes in `vehshare.ytd`.
3. If those codes are ETC1/ETC2/EAC with a confirmed layout, add them to `TextureReduction.layout` (mip-drop works on any 4x4 block format) with a size-match test.
4. Measure peak memory on device with the 15 MB mod.
5. Optional: route the older `GraphicsMemory.swift` RPF path (reader + new-archive writer) through the editor.

## Exact next task
Push this branch (`git remote add origin <url> && git push -u origin HEAD`), open the "Build YTD Studio IPA" run, and fix the first Swift compiler error it reports.

## Phases 3-8: NOT STARTED
YDR/YDD/YFT parsing + embedded texture optimization; YMAP/YTYP/YBN; YPT/YCD/YLD/YNV/YND/YMT/YMF; AWC/REL audio; OIV interpretation; ASI/DLL/script analysis; universal pipeline. Currently these formats get header inspection + raw preservation only (see FORMAT_CAPABILITIES.md).

## Session 2 next-task list (superseded by Phase 2 section above)
1. Push this repo to GitHub and confirm CI (macOS) passes `Tests/test_rpf7_editor_runtime.sh` and the iOS build.
2. Port `validate()` to Swift (`RPF7ArchiveValidator`) and run it after every rebuild.
3. Wire the editor into the UI: open RPF -> browse tree -> list `.ytd` members -> extract -> existing `YTDMipOptimizer` -> `replace` -> `rebuild` -> validate -> share. Run work in `Task.detached` with progress/cancel.
4. Then start Phase 2: write `Tools/rsc7_resource.py` to decode the RSC7 page layout (virtual/physical split via `page_size_from_flags`, already verified against a real YTD) and walk YDR drawable structures to find embedded texture dictionaries. Use the Michael De Santa `.ydr` sample as ground truth.
