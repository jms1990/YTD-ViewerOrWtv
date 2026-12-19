#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
{ echo "import Foundation"; awk '/^enum DDSExporter/,/^}/' "$ROOT/YTDPocketViewer/YTDMipOptimizer.swift"; } > "$TMP/dds.swift"
cat > "$TMP/main.swift" <<'SWIFT'
import Foundation
let a = [UInt8](DDSExporter.file(format: 0x35545844, width: 8, height: 4, mips: 1, data: Data(count: 32))!)
precondition(a.count == 160 && Array(a[0..<4]) == Array("DDS ".utf8) && a[12] == 4 && a[16] == 8 && Array(a[84..<88]) == Array("DXT5".utf8))
let b = [UInt8](DDSExporter.file(format: 0x20374342, width: 4, height: 4, mips: 1, data: Data(count: 16))!)
precondition(b.count == 164 && Array(b[84..<88]) == Array("DX10".utf8) && b[128] == 98)
print("DDS export OK")
SWIFT
swiftc "$TMP/dds.swift" "$TMP/main.swift" -o "$TMP/t" && "$TMP/t"
