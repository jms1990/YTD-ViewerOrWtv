# YTD Studio — Expanded Workshop Implementation

This update adds real working iOS workflows while preserving the existing YTD parser/editor, archive import, Files/Open In routing, and LiveContainer build workflow.

## Implemented in this update

### RPF7 archive reader and OPEN writer
- Parses RPF7 16-byte headers, entry count, masked name-table length, name-offset shift, and NONE/OPEN TOC markers.
- Refuses AES/NG encrypted TOCs rather than attempting to bypass encryption.
- Validates table bounds, directory child ranges, UTF-8 NUL-terminated names, and directory-tree cycles/depth.
- Builds the directory hierarchy and identifies directories, binary files, and RSC7 resource entries.
- Opens unencrypted binary entries, including raw-DEFLATE compressed members with exact uncompressed-size verification.
- Opens resource members as raw RSC7 files only when size and signature checks pass.
- Refuses encrypted members and oversized/truncated entries.
- Includes an OPEN-style writer for new archives: builds a nested directory table, name table, 512-byte-aligned binary/resource payloads, validates 4 GiB offset limits, and writes to a staging file before moving into place.
- Writer stores binary files uncompressed and preserves raw RSC7 resource files with their system/graphics page flags. It does not write AES/NG encryption, compressed binary members, or resource sizes requiring the 24-bit sentinel.

### DDS decoding
- Reads legacy DDS headers and validates dimensions, payload bounds, and supported pixel formats.
- Decodes BC1/DXT1, BC2/DXT3, BC3/DXT5, BC4/ATI1 UNORM, BC5/ATI2 UNORM, and 32-bit masked RGB(A) data to a UIKit preview.
- Reports dimensions, codec, and declared mip count.
- This is a decoder/preview path. It does **not** encode DDS, convert BC6H/BC7, or rebuild arbitrary YTD resources.

### 3D Model Workshop
- SceneKit viewport with orbit, pan, zoom, default lighting, and antialiasing.
- Model I/O import path for interchange formats and SceneKit import for DAE/SCN.
- Recognized interchange extensions: OBJ, DAE, SCN, USDZ, STL, PLY. The archive includes a small demo vehicle OBJ/MTL pair for testing.
- Scene hierarchy, mesh/vertex/triangle statistics, center, uniform scale, and Y rotation.
- OBJ export writes transformed triangle geometry and vertices.
- OBJ export currently omits material/texture libraries, UVs, normals, skinning, bones, animations, collision metadata, and non-triangle primitives.
- GTA YDR/YDD/YFT/YBN are **not** parsed by this viewer. They require GTA-specific RSC7 resource readers and serializers.

### Metadata resource editor
- UTF-8 text editing for XML, META, INI, CFG, JSON, TXT, DAT, and text-form YMT resources.
- JSON syntax validation and XML well-formedness validation.
- Atomic in-place save with a one-time original backup, plus save-copy workflow.
- No GTA-specific META schema validation or binary YMT serialization is claimed. Non-UTF-8 and oversized text files are refused by the editor.

### Reversible mod projects
- Creates and reopens projects under the app Documents directory.
- Maintains `Originals/`, `Working/`, and a versioned `project.json` manifest.
- SHA-256 hashes for original and working copies.
- Replacement makes a timestamped backup of the previous working copy.
- Restore copies the protected original back to the working area.
- Working assets can be shared/exported individually.

## Still not implemented

- RPF7 whole-archive extraction UI, encrypted AES/NG key workflows, and writing compressed binary members or large-resource sentinel entries.
- GTA RSC7 model/drawable/fragment/collision/map/animation/particle/audio serializers.
- BC4/BC5 signed/DX10 variants, BC6H/BC7 decoding and encoding; DDS encoding.
- YTD BC2/BC3 texture replacement and valid serializer support.
- Full UV/material editing and full-fidelity OBJ/FBX export.
- Vehicle, clothing, weapon, blood/effect, map, animation, audio, shader, and OIV semantic editors.
- Device-specific LiveContainer verification.

## Validation performed

- Swift frontend syntax parse of all app Swift files.
- Existing archive/YTD fixture and contract tests.
- New source-contract tests for DDS decoding, metadata editing, model workshop wiring, reversible projects, and RPF7 format handling.
- A compiled Swift/C runtime fixture test that parses and extracts raw, raw-DEFLATE, and RSC7 members; refuses an AES TOC; then builds and round-trips a nested OPEN RPF7 archive.
- Xcode project source registration and plist structural checks.

No Xcode/iOS SDK build was available in the current environment. Source parsing is not a substitute for compiling against Apple's SDKs or testing on-device.
