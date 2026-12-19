# Milestone 15 — Character auto-detection and mod control center

## Character set auto-detection

When a character RAGE resource (`.ydr`, `.ydd`, `.yft`, `.ytd`, `.ybn`, `.ytyp`, `.ymt`, `.ycd`, `.ypt`, `.ymap`, or `.ynv`) is opened in the asset inspector, the app now groups companion files sharing the same basename. It checks the containing directory and conventional sibling folders (`stream`, `data`, `metadata`, `textures`, `models`, `character`, and `characters`). The current file is included in the detected set, and each companion can be opened in the inspector.

The detector deliberately avoids scanning the whole Files provider or arbitrary directory trees. It is bounded to the selected file's immediate folder and a small set of conventional GTA folders.

## Mod Control Center

The inspector now opens a format-aware control center for character/model resources, textures, world/collision resources, animation/metadata/effects, script/script-hook files, archives, audio, and general mod files. It reports which workflows are genuinely available and what remains unsupported.

Added recognition and Files/Open In associations for `.asi`, `.dll`, `.lua`, `.cs`, and `.js`. UTF-8 script/config source can use the existing text editor. Plugin binaries are preserved and identified, but cannot be loaded as executable code or recompiled for Windows GTA V from an iOS app.

## Important technical boundary

There is no universal binary mod recompiler. Reducing file size or changing data safely may require texture block encoders, GTA RAGE resource serializers and pointer relocation, script compiler toolchains, audio bank compilers, or archive encryption support. Those format-specific writers are not fabricated by this milestone. Unsupported binary files remain unchanged and exportable.

## Validation

- Swift frontend syntax parse passed.
- 31 Python contract/fixture tests passed.
- RPF7 runtime parse/extract and OPEN archive build/round-trip passed.
- `Info.plist` and Xcode project property lists passed `plutil -lint`.
- A full iOS build still requires Xcode and the Apple iOS SDK on macOS.
