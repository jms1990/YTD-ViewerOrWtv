#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/main.swift" <<'SWIFT'
import Foundation
let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
let encryptedFixture = URL(fileURLWithPath: CommandLine.arguments[2])
let temp = FileManager.default.temporaryDirectory.appendingPathComponent("RPF7WriterTest-\(UUID().uuidString)", isDirectory: true)
try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temp) }
let archive = try RPF7ArchiveReader(url: fixture)
precondition(archive.encryptionLabel == "NONE (unencrypted)")
precondition(archive.entries.count == 3)
let raw = archive.entries.first { $0.path == "raw.bin" }!
let compressed = archive.entries.first { $0.path == "compressed.bin" }!
let resource = archive.entries.first { $0.path == "sample.ytd" }!
let rawBytes = try archive.extract(entryIndex: raw.index)
let compressedBytes = try archive.extract(entryIndex: compressed.index)
let resourceBytes = try archive.extract(entryIndex: resource.index)
precondition(rawBytes == Data("hello".utf8))
precondition(compressedBytes == Data("RPF7 raw deflate fixture".utf8))
precondition(resourceBytes.starts(with: Data("RSC7".utf8)))
do {
    _ = try RPF7ArchiveReader(url: encryptedFixture)
    fatalError("Encrypted TOC should have been refused")
} catch {
    print("Encrypted TOC correctly refused: \(error.localizedDescription)")
}
let rawURL = temp.appendingPathComponent("raw.bin")
let compressedURL = temp.appendingPathComponent("compressed.bin")
let resourceURL = temp.appendingPathComponent("sample.ytd")
try rawBytes.write(to: rawURL)
try compressedBytes.write(to: compressedURL)
try resourceBytes.write(to: resourceURL)
let rebuiltURL = temp.appendingPathComponent("roundtrip.rpf")
try RPF7ArchiveWriter.write(files: [
    RPF7WriteFile(path: "nested/raw.bin", sourceURL: rawURL),
    RPF7WriteFile(path: "nested/compressed.bin", sourceURL: compressedURL),
    RPF7WriteFile(path: "nested/sample.ytd", sourceURL: resourceURL)
], to: rebuiltURL)
let rebuilt = try RPF7ArchiveReader(url: rebuiltURL)
precondition(rebuilt.encryptionLabel == "OPEN (unencrypted TOC)")
precondition(rebuilt.entries.map(\.path).sorted() == ["nested", "nested/compressed.bin", "nested/raw.bin", "nested/sample.ytd"])
let rebuiltRaw = rebuilt.entries.first { $0.path == "nested/raw.bin" }!
let rebuiltCompressed = rebuilt.entries.first { $0.path == "nested/compressed.bin" }!
let rebuiltResource = rebuilt.entries.first { $0.path == "nested/sample.ytd" }!
let roundtripRaw = try rebuilt.extract(entryIndex: rebuiltRaw.index)
let roundtripCompressed = try rebuilt.extract(entryIndex: rebuiltCompressed.index)
let roundtripResource = try rebuilt.extract(entryIndex: rebuiltResource.index)
precondition(roundtripRaw == rawBytes)
precondition(roundtripCompressed == compressedBytes)
precondition(roundtripResource == resourceBytes)
print("RPF7 runtime fixture: parse/extract and OPEN archive build/round-trip passed")
SWIFT
python3 - "$ROOT/SampleFiles/RPF7_Unencrypted_Test_Fixture.rpf" "$TMP/RPF7_AES_Test.rpf" <<'PYTHON'
import pathlib, struct, sys
raw = bytearray(pathlib.Path(sys.argv[1]).read_bytes())
raw[12:16] = struct.pack("<I", 0x0FFFFFF9)
pathlib.Path(sys.argv[2]).write_bytes(raw)
PYTHON
clang -c "$ROOT/YTDPocketViewer/YTDInflater.c" -o "$TMP/YTDInflater.o"
swiftc -import-objc-header "$ROOT/YTDPocketViewer/YTDInflater.h" \
  "$ROOT/YTDPocketViewer/RPF7ArchiveReader.swift" "$ROOT/YTDPocketViewer/RPF7ArchiveWriter.swift" "$TMP/main.swift" "$TMP/YTDInflater.o" -lz -o "$TMP/rpf7-test"
"$TMP/rpf7-test" "$ROOT/SampleFiles/RPF7_Unencrypted_Test_Fixture.rpf" "$TMP/RPF7_AES_Test.rpf"
