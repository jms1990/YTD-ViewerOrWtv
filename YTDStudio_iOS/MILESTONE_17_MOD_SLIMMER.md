# Milestone 17 — Mod Slimmer (batch archive repack)

Open any ZIP/OIV/7Z/RAR/TAR/CAB mod in the archive workspace and tap **Slim mod for GTA V**. The engine runs the existing safety preflight, extracts to a temp folder, optionally shrinks DXT1 textures in every `.ytd` (each result is re-parsed before it replaces anything), keeps every other file byte-identical, repacks with the same relative paths, and verifies the output file count. OIV output is refused if `assembly.xml` is missing. A text report lists every changed or kept file. The source archive is never modified.

## Not done (stated plainly)
- RPF7 archives are not slimmed (the writer cannot emit compressed members; embedded RSC7 resources are not re-optimized).
- DXT3/DXT5/BC7 textures, models, collision, maps, scripts and `.asi/.dll` files are copied unchanged.
- YTD page flags are not rewritten, so in-game memory allocation is unchanged; savings are on-disk/transfer size.
- Lossless-only repacking usually saves little, since mod archives are already compressed.
- Not compiled: no Swift toolchain was available. Build via the GitHub Actions workflow or Xcode, then test on device and in a copy of GTA V.

## Lossless RSC7 recompression (all GTA resources)
Any file whose first 4 bytes are `RSC7` (YTD, YDR, YDD, YFT, YBN, YMAP, YTYP, YCD ...) is re-encoded at DEFLATE level 9. It is kept only if the old stream consumed the whole payload, the new stream inflates to byte-identical data, and the file is smaller. Checked against the bundled samples with the real C code: ydr 568,751 -> ~568,270; ytyp 500 -> ~496; sample ytd 18,785 -> ~18,354; ybn and michael_de_santa.ytd kept (no gain). Expect roughly 0-2% savings, because mod files are already compressed. Meaningful reduction needs lossy texture reduction, currently DXT1 only.

## OIV manifest awareness
For `.oiv` packages the slimmer parses `assembly.xml` (read-only, XML external entities off), collects every `source="..."` path (backslashes and case normalized), and after repacking confirms each listed file that existed originally is still in the output. If any is lost, nothing is exported. Files the original package already failed to include are reported as a warning, not hidden. `assembly.xml` itself, including `<archive>`, `<xml>` edit blocks and `createIfNotExist` entries, is copied byte-for-byte. The slimmer does not interpret or validate those install actions.
