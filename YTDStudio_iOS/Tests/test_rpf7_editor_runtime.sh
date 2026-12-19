#!/usr/bin/env bash
# Compiles RPF7ArchiveEditor.swift natively and runs it against the real fixture.
# Verified with Swift 6.0.3 (Linux) in the authoring sandbox; also runs in CI on macOS.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
cat > "$TMP/main.swift" <<'SWIFT'
import Foundation
func check(_ c: @autoclosure () throws -> Bool, _ m: String) rethrows { if !(try c()) { fatalError("FAILED: " + m) } }
let fixture = URL(fileURLWithPath: CommandLine.arguments[1])
let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("RPFEditorTest-\(UUID().uuidString)")
try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tmp) }

let a = try RPF7ArchiveEditor(url: fixture)
check(a.walk().map(\.path) == ["raw.bin", "compressed.bin", "sample.ytd"], "browse")
let rawOut = tmp.appendingPathComponent("raw"); try a.extract(a.find("raw.bin")!, to: rawOut)
try check(try Data(contentsOf: rawOut) == Data("hello".utf8), "extract stored")
let cOut = tmp.appendingPathComponent("c"); try a.extract(a.find("compressed.bin")!, to: cOut)
try check(try Data(contentsOf: cOut) == Data("RPF7 raw deflate fixture".utf8), "extract deflate")

// No-op rebuild keeps every member identical.
let same = tmp.appendingPathComponent("same.rpf"); try a.rebuild(to: same)
let s = try RPF7ArchiveEditor(url: same)
check(s.walk().map(\.path) == a.walk().map(\.path), "noop tree")

// Edit: insert compressed text, replace resource, delete raw.bin, rebuild, reparse.
let payload = tmp.appendingPathComponent("p.dat"); try Data(repeating: 0x41, count: 100_000).write(to: payload)
try a.insert("dlc/x64/data.dat", from: payload, compress: true)
var rsc = Data("RSC7".utf8); let sys: UInt32 = 0x2000_0010, gfx: UInt32 = 0x6000_0000
for v in [UInt32(((sys >> 28) << 4) | (gfx >> 28)), sys, gfx] { withUnsafeBytes(of: v.littleEndian) { rsc.append(contentsOf: $0) } }
rsc.append(Data(repeating: 7, count: 64))
let rscURL = tmp.appendingPathComponent("n.ytd"); try rsc.write(to: rscURL)
try a.replace("sample.ytd", with: rscURL)
try a.delete("raw.bin")
let out = tmp.appendingPathComponent("edited.rpf"); try a.rebuild(to: out)
let b = try RPF7ArchiveEditor(url: out)
check(b.find("raw.bin") == nil, "deleted")
let d = b.find("dlc/x64/data.dat")!; check(d.isCompressed && d.storedLength < 1000 && d.unpacked == 100_000, "compressed insert")
let dd = tmp.appendingPathComponent("dd"); try b.extract(d, to: dd)
try check(try Data(contentsOf: dd) == Data(repeating: 0x41, count: 100_000), "round-trip data")
let rr = tmp.appendingPathComponent("rr"); try b.extract(b.find("sample.ytd")!, to: rr)
try check(try Data(contentsOf: rr).dropFirst(16) == rsc.dropFirst(16), "resource body")

// Safety.
do { try a.insert("../evil.bin", from: payload); fatalError("traversal accepted") } catch {}
do { try a.rebuild(to: out); fatalError("overwrite accepted") } catch {}
do { try a.replace("compressed.bin", with: rscURL); fatalError("type change accepted") } catch {}
var bad = try Data(contentsOf: fixture); bad[0] = 0x58
let badURL = tmp.appendingPathComponent("bad.rpf"); try bad.write(to: badURL)
do { _ = try RPF7ArchiveEditor(url: badURL); fatalError("bad magic accepted") } catch {}
bad = try Data(contentsOf: fixture); bad.replaceSubrange(12..<16, with: [0xF9, 0xFF, 0xFF, 0x0F])
try bad.write(to: badURL)
do { _ = try RPF7ArchiveEditor(url: badURL); fatalError("AES accepted") } catch {}
// Byte-swapped "7FPR" magic: refused by default, opened only on opt-in, variant preserved or normalised on rebuild.
let swappedURL = tmp.appendingPathComponent("swapped.rpf"); try a.rebuild(to: swappedURL, magic: .swapped)
try check(try Data(contentsOf: swappedURL).prefix(4) == Data("7FPR".utf8), "swapped write")
do { _ = try RPF7ArchiveEditor(url: swappedURL); fatalError("7FPR accepted without opt-in") } catch {}
check(RPF7ArchiveEditor.diagnoseMagic(swappedURL) == .swapped, "diagnose swapped")
let sw = try RPF7ArchiveEditor(url: swappedURL, allowSwappedMagic: true)
check(sw.magicVariant == .swapped && sw.walk().map(\.path) == a.walk().map(\.path), "open swapped")
let keep = tmp.appendingPathComponent("keep.rpf"); try sw.rebuild(to: keep)
try check(try Data(contentsOf: keep).prefix(4) == Data("7FPR".utf8), "variant preserved")
let norm = tmp.appendingPathComponent("norm.rpf"); try sw.rebuild(to: norm, magic: .standard)
check(RPF7ArchiveEditor.diagnoseMagic(norm) == .standard, "normalised")
var junk = try Data(contentsOf: swappedURL); junk.replaceSubrange(4..<8, with: [0, 0, 0, 0])
let junkURL = tmp.appendingPathComponent("junk.rpf"); try junk.write(to: junkURL)
check(RPF7ArchiveEditor.diagnoseMagic(junkURL) == nil, "7FPR alone is not enough")
print("RPF7ArchiveEditor runtime: parse/extract/edit/rebuild/reparse/safety passed")
SWIFT
clang -c "$ROOT/YTDPocketViewer/YTDInflater.c" -o "$TMP/YTDInflater.o"
swiftc -import-objc-header "$ROOT/YTDPocketViewer/YTDInflater.h" \
  "$ROOT/YTDPocketViewer/RPF7ArchiveEditor.swift" "$TMP/main.swift" "$TMP/YTDInflater.o" -lz -o "$TMP/editor-test"
"$TMP/editor-test" "$ROOT/SampleFiles/RPF7_Unencrypted_Test_Fixture.rpf"
