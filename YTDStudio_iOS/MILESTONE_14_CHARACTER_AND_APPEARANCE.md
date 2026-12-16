# Milestone 14 — Character inputs and full appearance controls

## Supplied character assets

The app bundles the four files supplied in this conversation under `SampleFiles/Michael_De_Santa_Character/` and copies that folder into the app bundle. The home screen's **Character files** action lists the four assets and opens them through the existing file-routing/inspection pipeline.

| File | RSC7 resource kind | Current app capability |
|---|---|---|
| `michael_de_santa.ydr` | Drawable | Signature/extension inspection and original preservation |
| `michael_de_santa.ytd` | Texture dictionary | Existing supported Legacy YTD parser, texture inspection and current BC1 replacement workflow |
| `michael_de_santa.ybn` | Collision | Signature/extension inspection and original preservation |
| `michael_de_santa.ytyp` | Archetype definitions | Signature/extension inspection and original preservation |

All four supplied files have an `RSC7` signature. The YDR/YBN/YTYP payloads are not yet native structured editors. The app does not claim to display or modify Michael's 3D model, skeleton, collision geometry, or archetype data from these files yet.

## Appearance settings

`StudioAppearance` stores preferences in `UserDefaults`. The settings screen offers:

- Seven palette presets: Neon, Ocean, Violet, Crimson, Forest, Paper, and Mono.
- System, Light, and Dark appearance modes.
- Six layout treatments: Cards, Flat/Minimal, Glass panels, Terminal, Sharp corners, and Pill/Rounded.
- Custom accent, background, panel, and primary text colors.
- Text scale, corner radius, and Compact/Comfortable/Spacious content spacing.
- Reduced-motion and haptic-feedback preferences, plus full reset.

The global tint and color scheme are applied at the app root. Home workbench cards use the selected surface/layout treatment. Some platform-native controls and existing specialized editor surfaces may retain native or view-specific styling.

## Validation

- `swiftc -frontend -parse YTDPocketViewer/*.swift`
- `python3 -m unittest discover -s Tests -v` — 27 tests pass.
- `bash Tests/test_rpf7_reader_runtime.sh` — pass.
- `plutil -lint` on Info.plist and project.pbxproj — pass.

An actual iOS SDK/Xcode build is not available in this environment; build the project in Xcode or use the macOS GitHub Actions workflow to validate the full app target.
