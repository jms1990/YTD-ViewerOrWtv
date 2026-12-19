#!/usr/bin/env bash
# Compiles every Foundation-only engine of the app together with Tests/engines_runtime_main.swift and
# runs it against SampleFiles/. Works with swiftc on Linux and macOS (CI runs it before the iOS build).
# Optional: PE_SAMPLES=/path/a.dll:/path/b.dll to also parse real PE files.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/YTDPocketViewer"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
ENGINES=(StudioPlatform YTDCore BlockResampler RPF7ArchiveEditor RPFTexturePipeline YTDMipOptimizer
         GTAResourceEngine PluginScriptAnalyzer ZipArchive AudioEngine OIVPackage DDSTextureReducer GraphicsBudget UniversalModEngine ModIntegrity ModIntelligence StudioStorage DeviceProfile AssetFormatRegistry RPF7ArchiveReader RPF7ArchiveWriter IOSPortCompatibility BlackPortRuntime BlackPortDiagnostics MemoryGovernor MemoryFit AudioOptimizer TextureCodec BlackPortPackage)
FILES=(); for e in "${ENGINES[@]}"; do FILES+=("$SRC/$e.swift"); done
cp "$ROOT/Tests/engines_runtime_main.swift" "$TMP/main.swift"
clang -c "$SRC/YTDInflater.c" -o "$TMP/YTDInflater.o"
swiftc -O -import-objc-header "$SRC/YTDInflater.h" "${FILES[@]}" "$TMP/main.swift" "$TMP/YTDInflater.o" -lz -o "$TMP/engine-tests"
"$TMP/engine-tests" "$ROOT"
