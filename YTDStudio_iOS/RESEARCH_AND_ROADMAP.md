# External research and implementation inspiration

This document records external projects consulted for architecture and feature direction. It is not a claim that their code has been incorporated.

| Project | Useful design ideas / documented capabilities | Reuse constraint |
|---|---|---|
| [ARCHON](https://github.com/fatumorg/archon) | Nested RPF browsing, backup-first/reversible edits, YTD preview/export/replace, metadata text editing, OIV package workflows, read-only model previews. | MIT. Desktop C++23/Qt application; use as workflow/format reference, not as an iOS drop-in. |
| [Sollumz](https://github.com/Sollumz/Sollumz) | GTA V model/map/animation asset coverage: YDD, YDR, YFT, YBN, YTYP, YCD, partial YMAP; materials, shaders, bones and animations. | GPL-3.0; Blender add-on requiring Blender 4+. No source copied. |
| [rage-engine-formats](https://github.com/Kalmarv/rage-engine-formats) | Rust readers for RPF7, RSC7, YDR/YFT/YDD/YTD/YBN/YCD, META, YMAP/YTYP and shader data; explicit malformed-input bounds checks. | GPL-3.0, Rust 1.99/edition 2024. Enhanced layouts for several formats; RPF keys supplied by user. Requires licensing and iOS FFI/build review. |
| [Unarchiver for iOS](https://github.com/merenkoff/Unarchiver) | File-by-file archive extraction, direct Files/Open In routing, protocol-based archive handler factory, per-entry metadata and tests. | README lists OwnNet Source License 1.0 and restrictions on embedding in closed systems. No code copied. |
| [libarchive-swift](https://github.com/kmworks/libarchive-swift) | Confirmed `entries`, `data(forEntryPath:in:)`, `readDataBlocks`, and safe extraction APIs. | BSD-2-Clause wrapper + upstream libarchive notices. Default XCFramework disables optional xz/lzma, bzip2, zstd, lz4 etc.; RAR is read-only; no archive creation API. |

## Product design principles taken forward

- Treat archives as navigable workspaces, not opaque blobs.
- Make opening one selected archive entry a first-class action.
- Keep original source archives unchanged; edit a working copy and export a new artifact.
- Keep a change history/undo journal before adding in-place editing.
- Distinguish file recognition, inspection, extraction, editing, rebuilding, and game compatibility as separate capability levels.
- Keep binary metadata read-only if a round-trip encoder cannot reproduce valid output.
- Require actual parsers and real resource dependencies before showing a model or map preview.
- Keep encryption keys user-supplied; never package GTA game keys.
