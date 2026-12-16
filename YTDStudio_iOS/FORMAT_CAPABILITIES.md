# YTD Studio format capability inventory — expanded asset workshop

This inventory describes implemented code paths in this source archive. A format being recognized or extractable does not imply it can be edited or rebuilt in its native format.

| Format / operation | Current status | Verified boundary |
|---|---|---|
| GTA V Legacy YTD, RSC7 version 13 | Inspection | Parses resource page sizes, dictionary arrays, texture metadata and payload bounds. |
| YTD texture names and hashes | Inspection | Checks name hashes against the dictionary hash table. |
| DXT1 / BC1 texture preview | Supported | Included decoder previews the base mip level. |
| DXT1 / BC1 replacement | Supported with limits | Replaces an existing texture at its original dimensions and rebuilds the existing mip chain. |
| DXT1 / BC1 YTD rebuild | Supported with limits | Preserves the existing resource layout and verifies a decompression round trip. |
| DXT1 / BC1 optimization | Supported with limits | Resizes supported textures, regenerates mipmaps, checks overlapping payload ranges and validates decompressed output. |
| BC2 / DXT3 and BC3 / DXT5 DDS | Preview decode | The new DDS decoder handles legacy BC2/BC3 block payloads; YTD resource replacement/rebuild remains unsupported for these formats. |
| BC4 / BC5 DDS | Preview decode (UNORM) | ATI1/BC4U and ATI2/BC5U fourCC payloads are decoded for preview only; no signed or DX10 variants and no YTD serializer. |
| BC6H / BC7 | Unsupported for decode/encode | No decoder or writer is included. |
| DDS | Preview decode / DXT1 export | Decodes BC1/DXT1, BC2/DXT3, BC3/DXT5, BC4/ATI1 UNORM, BC5/ATI2 UNORM, and 32-bit masked RGB(A) into a preview. Existing YTD editor can export DXT1 replacement payload as DDS. No general DDS writer, signed/DX10 BC4/5 variants, or BC6H/BC7 support. |
| PNG/JPEG/other UIKit-readable images | Replacement input | Used as source images for the DXT1 replacement path. |
| ZIP | Browse / extract / create | libarchive reads entries and safely extracts; ZIPFoundation creates rebuilt ZIP archives. Individual regular entries up to 128 MiB can be opened inside the app. Password-protected archives are not supported. |
| 7Z | Browse / extract / open selected entry (codec-dependent) | libarchive reader is linked with 7zip format support. Encrypted archives and codec/filter variants not enabled in the bundled build are not supported. No 7Z writer. |
| RAR / RAR5 | Browse / extract / open selected entry (read-only) | libarchive supports RAR readers; encrypted entries are not supported. RAR creation is not implemented. |
| TAR / TAR.GZ / TGZ | Browse / extract / open selected entry | libarchive tar reader and gzip filter are enabled. |
| CAB | Browse / extract / open selected entry | libarchive CAB reader is enabled. |
| LHA/LZH, AR, CPIO, ISO9660, WARC, MTREE | Browse / extract / open selected entry | These are additional read formats enabled by the selected libarchive XCFramework; they are generic archive/container formats, not GTA V asset formats. |
| OIV | Inspect / extract / ZIP-container repack | OIV is treated as a ZIP-based container. Repack is enabled only when `assembly.xml` exists. This does not validate OpenIV installation semantics, scripts, target game paths, or package compatibility. |
| RPF7 TOC (NONE / OPEN) | Read and inspect | Parses the 16-byte header, entry table, name table, name-offset shift, directory hierarchy, binary/resource entry kinds, and member metadata. AES/NG TOCs are refused; key input and decryption are not implemented. |
| RPF7 binary entries | Extract / open selected | Unencrypted binary entries support stored (uncompressed) data and raw-DEFLATE members with output-size verification. Encrypted members are refused. |
| RPF7 RSC7 resource entries | Extract / open selected, bounded | Extracts raw RSC7 resource bytes only when the stored size is in range and the payload signature validates. No RSC7 inner decompression or semantic resource parsing is claimed. |
| RPF7 OPEN writer | Write / round-trip tested | Builds new unencrypted OPEN archives with a validated directory tree, stored binary members, and raw RSC7 resource entries. Uses 512-byte alignment and format offset checks. Does not write AES/NG encryption, compressed binary members, or large-resource sentinels. |
| OBJ, DAE, SCN, USDZ, STL, PLY | Interchange preview/edit/export | SceneKit/Model I/O imports supported interchange scenes; the workshop provides transforms and triangle/vertex inspection and exports OBJ. UV/material/rig/animation fidelity is not preserved by current OBJ export. |
| YDR, YDD, YFT, YBN, YLD | Unsupported as GTA resources | No GTA V RSC7 drawable/fragment/collision parser or rebuild handler. |
| YCD, YFD | Unsupported | No animation parser or playback implementation. |
| YMAP, YTYP, YND, YNV, YWR | Unsupported | No map/world-resource parser. |
| XML, text-form META, INI, CFG, JSON, TXT, DAT, text-form YMT | Text editing | UTF-8 text editor with JSON/XML syntax checks, atomic save, one-time original backup, and save-copy. No GTA-specific schema validation or binary YMT serializer. |
| REL / binary metadata | Unsupported | No native binary parser or serializer. |
| FXC / shader / material resources | Unsupported | No shader or material parser/compiler. |

## In-app asset inspector and archive entry opening

- RPF7 uses a dedicated reader for unencrypted NONE/OPEN TOCs. It parses the root directory and child ranges, validates entry/name-table bounds, applies the header name-offset shift, and lists directory, binary, and RSC7 resource entries. Binary stored members are extracted directly; raw-DEFLATE members are decompressed with declared-size verification. Resource entries are copied raw only after the stored size and `RSC7` signature validate. AES/NG TOCs and encrypted binary members are refused; no key recovery or encryption bypass is attempted. RPF writing is available for new unencrypted OPEN archives only; AES/NG encryption and compressed binary writing are not implemented.
- The generic inspector runs a bounded signature registry against the actual file header (not just its extension) for RSC7, RPF7, DDS, PNG, JPEG, BMP, TIFF, ZIP, 7-Zip, RAR, GZIP, PDF, and RIFF containers.
- It distinguishes a matching signature, a signature/extension mismatch, an extension-only classification, and an unknown file. An RSC7 signature does not by itself identify which RAGE resource type is inside; it is not treated as a model parser.
- Regular archive entries can be opened individually up to 128 MiB using libarchive's selected-entry data API. The bytes are staged under a unique app-owned temporary filename and routed through the same importer as Files/Open In.
- `.ytd` entries are sent to the existing YTD parser/editor; nested supported archives open in the archive workspace; common images and text/metadata files open in the inspector, with the dedicated UTF-8 metadata editor available for supported text extensions; unknown binaries show bounded header/file information and can be shared/exported unchanged.
- The generic inspector provides dedicated launchers for the metadata editor and interchange 3D workshop. It does not claim that YDR/YDD/YFT/YBN/YCD/YMAP/YTYP/FXC or other unimplemented GTA resources can be modified or rebuilt.
- RPF7 entry extraction uses the dedicated parser and validates archive-relative 512-byte data offsets against the aligned data region.

## Import behavior

- In-app file picker uses the generic item type alongside the registered YTD type, so unknown extensions are not filtered out by a narrow allow-list.
- iOS document registration advertises `.ytd`, common mod archive extensions, and `.rpf` for Files / Open In handoff. The system's app handoff list can still vary by iOS version and LiveContainer behavior.
- Incoming URLs are routed by extension. YTD files use coordinated security-scoped reads and background parsing. Generic archives are staged and indexed with libarchive. RPF7 files are staged with a 4 GiB format ceiling, then indexed with the dedicated reader.
- Milestone 19: the Mod Optimizer imports multiple files and folders through a UIKit document picker and copies them into a per-project `original/` folder. The legacy single-file open button uses the same picker. See MILESTONE_19_MOD_OPTIMIZER.md.

## Archive safety

- Generic libarchive source size is limited to 1 GiB. RPF7 staging supports up to the format-specific 4 GiB ceiling.
- Extraction is refused above 25,000 entries, 1 GiB total declared expanded size, or 512 MiB for any one member.
- Absolute paths, parent traversal, backslash paths, NUL paths, encrypted entries, and symbolic/hard-link entries are rejected by preflight checks. libarchive extraction also uses safe writes and no-overwrite options.
- Original archive files are never modified. Extraction occurs in a unique temporary directory.
- Password prompts, archive progress callbacks, cancellation, multi-volume archive assembly, and native 7Z/RAR creation are not implemented.

## Rebuild semantics

- The archive workspace can create a new ZIP from the extracted folder. It never overwrites the source archive.
- OIV repackaging writes a ZIP container with an `.oiv` suffix only if an `assembly.xml` manifest is found. Users must independently validate the manifest, package paths, and OpenIV behavior.
- There is no native RAR or 7Z writer. RAR creation is proprietary/licensing constrained; libarchive's Swift wrapper exposes extraction but not archive creation.
- RPF7 can build a new unencrypted OPEN archive from a Mod Project. It does not modify an existing archive in place, write AES/NG encryption, or support compressed binary output. Whole-archive extraction UI is not implemented.

## Verification scope

The source has passed Swift syntax parsing, project/plist structural checks, and Python fixture/contract tests. This is not an Xcode iOS SDK build. The added SPM dependencies must resolve and compile on the macOS GitHub Actions runner. Actual iPhone/LiveContainer Files handoff, archive extraction, and output compatibility still require device testing.


## Character sample pack (Milestone 14)

Bundled sample inputs: `michael_de_santa.ydr`, `michael_de_santa.ytd`, `michael_de_santa.ybn`, and `michael_de_santa.ytyp`. All four have an RSC7 envelope. `.ytd` is handled by the existing supported YTD parser. `.ydr`, `.ybn`, and `.ytyp` currently receive signature/extension identification and safe original-file preservation only; no claim of native drawable mesh, collision-shape, or archetype editing is made.


## Milestone 16 additions

Standalone raster image files (PNG, JPEG, TIFF, BMP, GIF, HEIC/HEIF) can be decoded, resized, and re-encoded to PNG/JPEG/HEIC with adjustable lossy quality and optional metadata retention. The optimizer writes a new file and reports size savings. It does not rewrite textures inside YTD/RSC7 resources or DDS block-compressed payloads.
