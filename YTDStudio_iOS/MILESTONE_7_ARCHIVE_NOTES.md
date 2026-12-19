# Milestone 7 — Files handoff and archive workspace

## Implemented

- Registered custom iOS document types for `.ytd`, common mod archive formats, and `.rpf`.
- Kept the in-app picker generic (`UTType.item`) so it does not filter unknown extensions before signature inspection.
- Routed incoming file URLs and in-app selections through one import router.
- Added signature fallback for RSC7 YTD, RPF7, ZIP/OIV, 7z, RAR, CAB, and TAR.
- Added coordinated, security-scoped reads for provider-backed URLs.
- Added a libarchive-backed archive index and extraction workspace.
- Added ZIPFoundation-backed ZIP output creation.
- Added OIV repack gating on `assembly.xml` presence.
- Added RPF7 header-only inspection without copying large RPF files.
- Added archive extraction preflight limits and path/link/encryption checks.
- Pinned Swift Package dependencies and added their notices to the app bundle.
- Added CI package-resolution and Python fixture/contract-test steps.

## Verified in this environment

- 11 Python tests pass (7 archive import contract tests + 4 sample YTD envelope tests).
- Swift source syntax parse passes for both Swift files.
- `Info.plist` and Xcode project parse successfully with `plutil`.
- GitHub Actions workflow YAML parses.
- IPA build script passes `bash -n`.
- ZIP archive integrity checked after packaging.

## Not verified here

This environment does not contain Xcode, the iOS SDK, or network access to resolve Swift Package Manager dependencies. Therefore no iOS compile or IPA was produced here. The GitHub Actions workflow now resolves the pinned packages and performs the device SDK build. A successful CI run and physical iPhone/LiveContainer testing are still required.

## Important capability boundaries

- RPF directory parsing, extraction, encryption support, and rebuilding are not implemented.
- Native 7Z and RAR archive creation are not implemented. ZIP creation is implemented.
- OIV repackaging creates a ZIP container with an `.oiv` suffix only after finding `assembly.xml`; it does not validate OpenIV installation instructions or game paths.
- Archive password prompts, multi-volume archives, extraction progress callbacks, and cancellation are not implemented.
- GTA V model, animation, map, shader, and material engines remain unsupported.
- YTD rebuilding remains limited to the existing Legacy RSC7 v13 / DXT1 path.
