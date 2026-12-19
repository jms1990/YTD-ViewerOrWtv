# Milestone 8 — In-app opening and asset inspection

## Changes in this milestone

- Added an `Open` action to regular archive-entry rows.
- Selected archive entries are read directly with `ArchiveReader.data(forEntryPath:in:)`, capped at 128 MiB, written atomically to a unique temporary file, and passed back to the app-level import router.
- Nested `.ytd` files therefore reach the existing YTD parser; nested archives reach the archive workspace; other files reach the new generic asset inspector.
- Added `GenericAssetInspectorView.swift` to the Xcode target. It provides previews for UIKit-readable raster images, bounded UTF-8/Latin-1 text previews for common metadata formats, a 64-byte hex header, file size, and a Share/Export action.
- Registered common GTA V resource, DDS, image, and metadata extensions for Files/Open In handoff.
- Fixed RPF7 header verification: the reader returns 16 bytes, so comparing the complete hex string to only four bytes always failed; it now checks the four-byte signature prefix.
- Kept original files unchanged. Imported and extracted payloads are staged as copies.

## Research used

- ARCHON's README describes an RPF-oriented workflow with nested archives, texture dictionaries, OIV packages, text/binary metadata, and explicit backup/reversible-change behavior. It also documents YTD texture import/export and a read-only model viewer. Its license is MIT; no ARCHON source was copied into this project.
- Sollumz documents import/export support for YDD, YDR, YFT, YBN, YTYP, YCD and partial YMAP, plus models, maps, animations, materials and shaders. It is a Blender add-on requiring Blender 4+, so it is a desktop reference rather than a directly reusable iOS engine. It is GPL-3.0; no code was copied.
- `rage-engine-formats` documents readers for RPF7, RSC7, YDR/YFT/YDD/YTD/YBN/YCD, META, YMAP/YTYP and shader formats. Its README says some readers target GTA V Enhanced layouts and RPF access needs user-supplied key material. It is GPL-3.0 and uses Rust 1.99/edition 2024; integrating it into this iOS app would require an explicit FFI/build/licensing review, so it was not silently embedded.
- The iOS Unarchiver project demonstrates per-entry extraction, Files/Open In routing, and protocol-based archive handlers. Its README lists a custom OwnNet license with restrictions on embedding in closed applications, so its code was not reused. Its format list is not treated as proof that our libarchive build supports the same compression filters.
- The `libarchive-swift` README confirms the APIs used here: archive entry listing, selected-entry data reads, and safe extraction. It explicitly states RAR is read-only, archive writing is not exposed by its Swift wrapper, and optional filters such as bzip2, xz/lzma, zstd and lz4 are disabled in its default XCFramework.

## Verification

- 14 Python contract/fixture tests pass.
- Swift frontend syntax parsing passes for all three Swift source files.
- Info.plist and Xcode project parse with `plutil -lint`.
- The new Swift file is listed in the Xcode Sources build phase and project group.
- No Xcode/iOS SDK build was possible in this Linux environment. Package resolution, Swift type-checking against iOS SDK frameworks, device installation, Files handoff, and LiveContainer runtime behavior remain unverified until the macOS GitHub Actions workflow and an actual device test run.

## Remaining limitations

- RPF7 directory parsing, encryption/key handling, extraction and rebuilding are not implemented.
- Native 7Z/RAR writers are not implemented; RAR reading is read-only.
- ZIP is the only archive output format currently built by the app. OIV repackaging remains a ZIP-container operation gated by manifest presence, not a verified OpenIV-compatible package build.
- YTD editing remains limited to the existing Legacy RSC7 v13 / DXT1 implementation.
- Generic inspection is not model, map, shader, animation, or metadata editing.
- No multi-select import queue, folder browser, password prompt, progress callback, or cancellation is implemented yet.

## Next engineering steps

1. Add iOS UI tests that open sample `.ytd`, `.zip`, `.rar`, `.7z`, `.dds`, `.png`, `.ydr`, and nested archive entries from Files and from the in-app picker.
2. Add a protocol-based `AssetHandler` registry so the generic inspector can hand off to independent parsers/editors.
3. Implement a validated Legacy/Enhanced YTD texture codec matrix with round-trip fixtures and mipmap preservation.
4. Prototype RPF7 reading using a permissively licensed implementation or a carefully reviewed Rust FFI. Encrypted RPF support must use keys supplied by the user from their own game installation; never bundle game keys.
5. Add editable metadata/text resources with encoding/line-ending preservation and transactional backups.
6. Add actual model previews only after geometry, skeleton, shader, and texture dependencies are parsed; do not substitute placeholder meshes.
7. Implement OIV 2.x manifest/command validation and real package generation before enabling OIV export claims.
