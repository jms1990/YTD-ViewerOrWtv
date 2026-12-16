#!/bin/bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
{ echo "import Foundation"; awk '/^enum BlockResampler/,/^}/' "$ROOT/YTDPocketViewer/GraphicsMemory.swift"; } > "$TMP/resampler.swift"
cat > "$TMP/main.swift" <<'SWIFT'
import Foundation
func flat(_ v: UInt8) -> [UInt8] { [v, v, 0, 0, 0, 0, 0, 0] }
let bc5 = Data(Array([[UInt8]](repeating: flat(200) + flat(50), count: 4).joined()))
precondition([UInt8](BlockResampler.halveChannels(bc5, width: 8, height: 8, channels: 2)) == flat(200) + flat(50))
let edge = Data(flat(0) + flat(255) + flat(0) + flat(255))
let out = [UInt8](BlockResampler.halveChannels(edge, width: 8, height: 8, channels: 1))
let index = (0..<6).reduce(0) { $0 | Int(out[2 + $1]) << (8 * $1) }
precondition(out.count == 8 && out[0] == 255 && out[1] == 0)
for i in 0..<16 { precondition((index >> (3 * i)) & 7 == (i % 4 < 2 ? 1 : 0)) }
print("BC4/BC5 resampler OK")
SWIFT
swiftc "$TMP/resampler.swift" "$TMP/main.swift" -o "$TMP/t" && "$TMP/t"
