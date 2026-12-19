# YTD Studio iOS 0.10.0 — Expanded GTA V Asset Workshop

This archive contains the iOS source project and two repeatable build paths. It does **not** contain a prebuilt IPA: this workspace is Linux-based and does not have Apple's Xcode/iOS SDK, so the iOS app cannot be compiled here. A real device-targeted IPA must be produced by the macOS GitHub Actions workflow or on a Mac.

## What is included
- Stable bundle identifier: `com.ytdstudio.ios`.
- Shared Xcode scheme (`YTDPocketViewer`).
- iOS registration for `.ytd` documents and Files sharing/open-in support.
- Incoming `.ytd`, common mod archive, OIV, `.rpf`, DDS, common image, metadata, and GTA V asset document registrations and URL routing.
- Archive entry-level Open actions: selected entries are read directly from the archive, staged to a unique app-owned temporary file, then routed back through YTD Studio's central import path.
- An in-app asset inspector with image/DDS previews, bounded text previews, binary header inspection, a metadata editor, an interchange 3D workshop, and original-file sharing for unsupported formats.
- Coordinated reads for Files/iCloud/document-provider URLs while security-scoped access is active.
- Regular-file, non-empty-file, and import-size validation before parsing.
- Background YTD parsing and a separate archive workspace.
- libarchive-swift 0.1.11 integration for ZIP, 7z, RAR/RAR5, TAR, TGZ/TAR.GZ, CAB, LHA/LZH, AR, CPIO, ISO9660, WARC and MTREE archive reading/extraction, subject to enabled codecs and encryption limitations.
- ZIPFoundation 0.9.21 integration for rebuilding extracted folders as new ZIP archives.
- OIV ZIP-container inspection/extraction and cautious repackaging only when `assembly.xml` is present.
- RPF7 unencrypted NONE/OPEN directory browsing, selected binary/RSC7 entry extraction, and a new OPEN archive writer available from Mod Projects. AES/NG TOCs and encrypted members are refused.
- The existing YTD parser, DXT1 replacement, and DXT1 texture optimizer.
- A macOS build script and a GitHub Actions workflow that build for the iOS device SDK, validate the app bundle, package `Payload/YTDStudio.app`, test the IPA ZIP structure, and emit a SHA-256 checksum.

## Recommended: build from iPhone using GitHub Actions
1. Extract this ZIP.
2. Create a GitHub repository and upload the **contents** of the `YTDStudio_iOS_Milestone_8` folder (the `.github` folder must be at the repository root).
3. In the repository, open **Actions** and allow workflows if GitHub asks.
4. Select **Build YTD Studio IPA for LiveContainer**. Choose **Run workflow** if it has not already run from the initial push.
5. Wait for every workflow step to show green. If a step fails, open it and use the error log; a failed run does not produce a valid IPA artifact.
6. Open the successful run and download `YTDStudio-LiveContainer-IPA`.
7. Extract the artifact ZIP. It contains `YTDStudio-LiveContainer.ipa`, a SHA-256 file, and import notes.
8. In LiveContainer, tap **+** and import the `.ipa`.

## Build on a Mac
From Terminal in this project folder, run:

```sh
./scripts/build-livecontainer-ipa.sh
```

The output is `build-livecontainer/YTDStudio-LiveContainer.ipa`.

## LiveContainer notes
The IPA is intentionally unsigned. It is built for the iOS device SDK and packaged in the standard `Payload/<App>.app` layout; it is **not** intended for direct Home Screen installation. Import it through LiveContainer, which must be configured with a signing certificate for the signing mode you use. LiveContainer's own documentation should be followed for its current setup and JIT-less requirements:

- https://livecontainer.github.io/docs/installation/standalone
- https://github.com/LiveContainer/LiveContainer

## Opening files from Files
- Use YTD Studio's **Import YTD file** button, or use Files → Share / Open In when iOS offers YTD Studio / LiveContainer.
- The in-app picker uses the generic item type alongside the YTD type, avoiding an extension-only filter that hides unknown file types.
- `.ytd` files are read through `NSFileCoordinator` with security-scoped access and parsed in a background task (256 MiB limit).
- ZIP, 7Z, RAR, OIV, TAR/TGZ, CAB archives are routed to the archive workspace. Archives are copied into app-owned temporary storage before indexing.
- `.rpf` files are routed to the dedicated RPF7 reader. Unencrypted NONE/OPEN TOCs can be browsed and selected unencrypted members can be opened; AES/NG encrypted TOCs and in-place existing-archive editing remain unsupported; Mod Projects can build new unencrypted OPEN archives.
- Files inside ZIP/7Z/RAR/TAR/CAB archives now have an `Open` action (regular, non-encrypted entries up to 128 MiB). The selected payload is read with libarchive's `data(forEntryPath:in:)` API and sent back through the same YTD Studio router. YTD entries open in the YTD editor; nested archives open in the archive workspace; images/text/other files open in the generic inspector.
- Archive extraction is protected by path/link/encryption and expanded-size preflight checks; see `FORMAT_CAPABILITIES.md`.
- The archive workspace can rebuild extracted files as ZIP. It can repack an OIV ZIP container only when `assembly.xml` is found. It does not create RAR or 7Z files.

The in-app picker currently selects one file at a time. Folder selection and multi-file batch import are not implemented. The generic inspector offers the dedicated metadata editor for supported UTF-8 text files and the interchange 3D workshop for supported model formats. Unsupported GTA binary resources remain read-only.

## Verification boundaries
The source archive has been checked for Swift syntax, Xcode project/plist structure, and ZIP integrity. The GitHub workflow is designed to perform an actual macOS iOS-SDK build and verify the produced app bundle and IPA structure. Until that workflow completes successfully, no IPA should be treated as built. Even after a successful CI build, physical iPhone installation, LiveContainer launch, file-picker behavior, and GTA V output compatibility still require device testing.

## Milestone 7 verification
- Swift syntax parsing passed for both Swift source files (syntax parse only; not an iOS SDK compile).
- Xcode project and Info.plist structural validation passed.
- Four sample YTD envelope tests passed.
- Archive-import contract tests cover project dependency registration, extension routing, file coordination, extraction safeguards, and OIV manifest gating.
- The macOS GitHub Actions runner must resolve the two Swift packages and perform the actual iOS SDK compile. Physical iPhone/LiveContainer handoff and extraction tests remain required.

## Existing format limitations
See `FORMAT_CAPABILITIES.md` for the full read/edit/rebuild matrix. In brief: YTD support is limited to Legacy RSC7 v13 and DXT1/BC1 writing; archive extraction depends on libarchive's compiled codecs; RAR and 7Z creation are unavailable; RPF7 supports unencrypted TOC browsing, selected-entry extraction, and new OPEN archive creation; AES/NG encryption remains unsupported; model, animation, map, and shader parsers are not implemented. Work on copies and keep backups of original game files.
\n\n## Milestone 9 addition\nSee `MILESTONE_9_NOTES.md` for signature registry behavior and its verification boundaries. Header detection does not substitute for parsing or rebuilding a GTA V resource.\n

## Expanded asset workshop update

The current source includes an interchange 3D workshop (SceneKit/Model I/O), a DDS preview decoder (BC1/BC2/BC3/BC4/BC5 and 32-bit RGB(A)), a UTF-8 metadata editor with XML/JSON validation and atomic backup saves, a reversible mod-project vault, an unencrypted RPF7 directory reader with selected-entry extraction, and an OPEN-style RPF7 writer with round-trip tests. See `MILESTONE_10_13_IMPLEMENTATION.md` and `FORMAT_CAPABILITIES.md` for exact supported operations and limitations.

RPF7 AES/NG encryption is not bypassed. New unencrypted OPEN RPF7 archives can be built from a Mod Project; AES/NG encryption and compressed binary members are not supported. GTA YDR/YDD/YFT resources are not yet imported into the SceneKit viewport; only interchange formats such as OBJ/DAE/SCN/USDZ/STL/PLY are supported there.


## Try the 3D workshop

Import `SampleFiles/Workshop_Demo_Vehicle.obj` from the Files app. Its companion `Workshop_Demo_Vehicle.mtl` defines simple body, glass, and tire materials. The sample is a Wavefront interchange model for testing the SceneKit/Model I/O viewport; it is not a GTA V `.ydr` resource.


## Milestone 14 — Character sample pack and appearance studio

The project now bundles the four user-supplied Michael De Santa resources under `SampleFiles/Michael_De_Santa_Character/` and includes them in the app as a browsable sample pack: `michael_de_santa.ydr` (drawable), `.ytd` (texture dictionary), `.ybn` (collision), and `.ytyp` (archetype definitions). The Character files button opens each original file through the existing import/inspection routing. The YTD parser remains the only one of these four with native structured parsing/editing; the other RSC7 payloads are identified and preserved, not represented as fully editable models/collision/archetypes.

Appearance customization is available from the sliders button in the home header. It saves locally and provides seven palette presets, System/Light/Dark mode, Cards/Flat/Glass/Terminal/Sharp/Pill layout styles, custom accent/background/panel/text colors, text scaling, corner radius, spacing density, reduced-motion preference, haptic preference, and reset controls. Global tint and color scheme apply app-wide; custom card styling is applied to the home workbench and native system controls may retain platform styling.


## Milestone 15 — Automatic character grouping and mod controls

Opening a GTA character resource now triggers same-basename companion discovery in the containing folder and conventional GTA subfolders. The inspector groups drawable/model, texture, collision, archetype, metadata, animation, and related resource companions into a browsable character set. The Mod Control Center identifies resource families and their real supported workflows, including script source/configuration and Script Hook plugin binaries. See `MILESTONE_15_AUTODETECTION_AND_MOD_CONTROL.md` for supported boundaries and validation.


## Milestone 16 — texture optimization

The asset inspector includes a working standalone raster-image optimization workflow: resize to a chosen maximum dimension, encode as PNG/JPEG/HEIC, adjust lossy quality, optionally preserve source metadata, compare output size, and export a new file without overwriting the original. This is not yet a YTD/RSC7 texture dictionary compiler; see `MILESTONE_16_TEXTURE_OPTIMIZER.md` for exact boundaries.
