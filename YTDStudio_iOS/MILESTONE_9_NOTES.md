# Milestone 9 — Signature-based asset identification

## Implemented

- Added a standalone `AssetFormatRegistry` with bounded header reads and explicit detection confidence.
- Added signature checks for RSC7, RPF7, DDS, PNG, JPEG, BMP, TIFF, ZIP, 7-Zip, RAR, GZIP, PDF, and RIFF containers.
- Added extension-only classifications for known GTA V resource extensions when no reliable universal signature is available.
- Added a visible format-detection panel to the generic inspector, including mismatch reporting and the explanation of what the signature does and does not prove.
- Kept unknown or mismatched files read-only and preserved the original file bytes.
- Registered the new Swift source in the Xcode project and added contract tests.

## Important boundaries

- RSC7 is a resource envelope signature, not proof that a file is a valid YTD/YDR/YFT/etc. resource. Type-specific parsers remain required.
- This milestone does not add a model viewer, model parser, RPF directory parser, arbitrary DDS decoder, or native resource serializer.
- Signature checks are identification aids, not full validation or malware scanning.

## Verification

Run `python3 -m unittest discover -s Tests -v`, Swift frontend syntax parsing, `plutil -lint`, and `bash -n scripts/build-livecontainer-ipa.sh`.
An Xcode/iOS SDK build still requires a macOS runner with package resolution; this Linux environment cannot produce or validate an IPA.
