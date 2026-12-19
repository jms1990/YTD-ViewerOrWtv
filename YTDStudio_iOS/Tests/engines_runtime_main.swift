import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// Runtime tests for the Foundation-only engines. Compiled together with the app's engine sources by
// Tests/test_engines_runtime.sh (Linux or macOS swiftc). Every check is Original -> Parse -> Modify ->
// Rebuild -> Parse again -> Validate, on the real bundled samples wherever one exists.

setvbuf(stdout, nil, _IONBF, 0)
var failures = 0, passes = 0
let verbose = ProcessInfo.processInfo.environment["VERBOSE"] != nil
func check(_ ok: @autoclosure () throws -> Bool, _ what: String, file: String = #file, line: Int = #line) {
    do { if try ok() { passes += 1; if verbose { print("  ok: \(what)") }; return } } catch { print("  error: \(error)") }
    failures += 1; print("FAIL [\(line)]: \(what)")
}
func expectThrows(_ what: String, line: Int = #line, _ body: () throws -> Void) {
    do { try body(); failures += 1; print("FAIL [\(line)]: expected error: \(what)") } catch { passes += 1 }
}

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let samples = root.appendingPathComponent("SampleFiles")
let michael = samples.appendingPathComponent("Michael_De_Santa_Character")
let tmp = try StudioFiles.makeWorkDirectory("EngineTests")
ActiveWorkRegistry.shared.remove(tmp)   // the test root is not a job: paths inside it must not all count as in use
defer { try? FileManager.default.removeItem(at: tmp) }
func file(_ name: String) -> URL { tmp.appendingPathComponent(name) }
final class AtomicFlag: @unchecked Sendable { private var done = false; func setOnce() -> Bool { if done { return false }; done = true; return true } }

// MARK: Hashes
print("== Hashes")
check(StudioHash.sha256Hex(Data("abc".utf8)) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad", "SHA-256 test vector")
check(StudioHash.sha256Hex(Data(repeating: 0x61, count: 1_000_000)) == "cdc76e5c9914fb9281a1c7e284d73e67f1809a48a497200e046d39ccc7112cd0", "SHA-256 1M 'a'")
check(YTDDocument.joaat("michael_de_santa") == 0x6BB1_47A7, "asset joaat matches hash stored in michael_de_santa.ytyp")
check(StudioHash.joaat("CMapTypes") == 0xD98B_B561, "case-sensitive meta name hash")

// MARK: YTD parse, real samples
print("== YTD parse, real samples")
let stripURL = samples.appendingPathComponent("04_a_sext_stripperinfernus.ytd")
let strip = try YTDDocument.open(url: stripURL, data: Data(contentsOf: stripURL))
check(strip.textures.count == 1 && strip.textures[0].width == 256 && strip.textures[0].height == 128, "stripper YTD dims")
check(strip.textures[0].formatName == "DXT1 / BC1" && strip.textures[0].mipLevels == 6, "stripper YTD format/mips")
check(strip.textures[0].estimatedGPUBytes == strip.textures[0].data.count, "GPU estimate equals stored mip chain")
check(YTDDocument.decodeDXT1RGBA(strip.textures[0].data, width: 256, height: 128)?.count == 256 * 128 * 4, "DXT1 decode")

let mURL = michael.appendingPathComponent("michael_de_santa.ytd")
let mData = try Data(contentsOf: mURL)
let m = try YTDDocument.open(url: mURL, data: mData)
check(m.textures.count == 1 && m.textures[0].formatName == "DXT5 / BC3" && m.textures[0].width == 512 && m.textures[0].mipLevels == 8, "michael YTD")

// Reduce 512 -> 256 and re-parse.
let red = try m.reduceTextures(policy: TextureReductionPolicy(maxEdge: 256))
let mr = try YTDDocument.open(url: mURL, data: red.data)
check(mr.textures[0].width == 256 && mr.textures[0].height == 256 && mr.textures[0].mipLevels == 7, "reduced dims/mips")
check(mr.textures[0].data == m.textures[0].data.subdata(in: (512 * 512)..<m.textures[0].data.count), "surviving mips byte-identical")
check(mr.textures[0].estimatedGPUBytes! * 4 < m.textures[0].estimatedGPUBytes! + 100, "GPU estimate dropped ~4x")
check(red.reducedCount == 1, "reduction reported")
expectThrows("nothing to reduce") { _ = try m.reduceTextures(policy: TextureReductionPolicy(maxEdge: 1024)) }
// Unsupported format is preserved, never reinterpreted.
var etcLike = m.resourceData
etcLike.writeUInt32LE(0x3143_5445, at: m.textures[0].metadataOffset + 0x58) // "ETC1"
var etcFile = Data(mData.prefix(16)); etcFile.append(try YTDDocument.deflateRaw(etcLike))
let etcDoc = try YTDDocument.open(url: mURL, data: etcFile)
check(etcDoc.textures[0].formatName.contains("ETC1"), "unknown FourCC reported raw")
if case .keep(let why) = etcDoc.planTextureReduction(policy: TextureReductionPolicy(maxEdge: 256))[0].1 { check(why.contains("not supported"), "ETC kept") } else { check(false, "ETC must be kept") }
// Corruption is detected.
var bad = mData; bad[20] ^= 0xFF
expectThrows("corrupted deflate") { _ = try YTDDocument.open(url: mURL, data: bad) }
expectThrows("not RSC7") { _ = try YTDDocument.open(url: mURL, data: Data("RPF7xxxxxxxxxxxxxxxxxxxx".utf8)) }

// MARK: Embedded texture dictionary (synthetic drawable: michael YTD dictionary moved to +0x1000, version 165)
print("== Embedded texture dictionary (synthetic drawable: michael YTD dictionary moved to +0x1000, version 165)")
var emb = m.resourceData
let dictHeader = emb.subdata(in: 0..<0x40)
emb.replaceSubrange(0x1000..<0x1040, with: dictHeader)
emb.replaceSubrange(0..<0x40, with: Data(count: 0x40))
var embFile = Data("RSC7".utf8); embFile.append(contentsOf: [165, 0, 0, 0]); embFile.append(mData.subdata(in: 8..<16))
embFile.append(try YTDDocument.deflateRaw(emb))
expectThrows("v165 refused without allowEmbedded") { _ = try YTDDocument.open(url: mURL, data: embFile) }
let e = try YTDDocument.open(url: file("x.ydr"), data: embFile, allowEmbedded: true)
check(e.dictionaryOffsets == [0x1000] && e.textures.count == 1 && e.textures[0].name == "michael_de_santa", "embedded dictionary found at 0x1000")
let er = try e.reduceTextures(policy: TextureReductionPolicy(maxEdge: 256))
let er2 = try YTDDocument.open(url: file("x.ydr"), data: er.data, allowEmbedded: true)
check(er2.textures[0].width == 256 && er2.version == 165, "embedded texture reduced, resource version kept")
check(er.data.prefix(16) == embFile.prefix(16), "RSC7 header preserved")
// Real drawable sample has no graphics segment -> no embedded textures; must fail cleanly.
let ydrURL = michael.appendingPathComponent("michael_de_santa.ydr")
expectThrows("real ydr has no graphics segment") { _ = try YTDDocument.open(url: ydrURL, data: Data(contentsOf: ydrURL), allowEmbedded: true) }

// MARK: Resource inspector, metadata, bounds
print("== Resource inspector, metadata, bounds")
let ybn = GTAResourceInspector.inspect(michael.appendingPathComponent("michael_de_santa.ybn"))
check(ybn.header?.version == 43 && ybn.warnings.isEmpty, "ybn header")
check(ybn.facts.contains { $0.0 == "Root bound" && $0.1.contains("composite") }, "ybn root bound composite")
let ydr = GTAResourceInspector.inspect(ydrURL)
check(ydr.header?.version == 165 && ydr.kind == .ydr && ydr.warnings.isEmpty, "ydr inspection")
let ytypURL = michael.appendingPathComponent("michael_de_santa.ytyp")
let meta = try MetaDocument(data: Data(contentsOf: ytypURL))
check(meta.rootBlock.name == "CMapTypes" && meta.structures.count == 2 && meta.blocks.count == 3, "meta schema")
let arch = meta.structure(named: StudioHash.joaat("CBaseArchetypeDef"))!
check(arch.length == 144 && arch.entries.count == 17, "CBaseArchetypeDef schema from file")
MetaNames.register(assetNames: ["michael_de_santa"])
let decoded = meta.decodedBlocks()
check(decoded.contains { $0.block.name == "CMapTypes" && $0.values.first.map { "\($0)".contains("michael_de_santa") } == true }, "decoded CMapTypes names archetype")
let deps = meta.dependencies()
check(deps.contains { $0.role == .textureDictionary && $0.hash == 0x6BB1_47A7 }, "ytyp textureDictionary dependency")
check(deps.contains { $0.role == .drawableDictionary } == false, "no drawable dictionary dependency")
// Safe in-place edit: lodDist 200 -> 150.
let archBlock = meta.blocks.firstIndex { $0.name == "CBaseArchetypeDef" }!
let (lodOff, lodType) = try meta.location(block: archBlock, instance: 0, field: "lodDist")
check(try lodType == .float && Float(bitPattern: meta.resource.u32(lodOff)) == 200, "lodDist reads 200")
let edited = try MetaDocument(data: try meta.applying([(archBlock, 0, "lodDist", .float(150))]))
check(try Float(bitPattern: edited.resource.u32(lodOff)) == 150, "lodDist edited and re-parsed")
expectThrows("type mismatch refused") { _ = try meta.applying([(archBlock, 0, "lodDist", .hash(1))]) }
expectThrows("unknown field refused") { _ = try meta.applying([(archBlock, 0, "noSuchField", .float(1))]) }

// MARK: ZIP read/write + real third-party ZIP
print("== ZIP read/write + real third-party ZIP")
let zipURL = file("t.zip")
let w = try ZipArchiveWriter(creating: zipURL)
let big = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 * 31 / 7) })
var rnd = Data(count: 70_000); for i in 0..<rnd.count { rnd[i] = UInt8(truncatingIfNeeded: (i &* 2654435761) >> 13) }
try w.add(path: "a/compressible.bin", data: big)
try w.add(path: "b/random.bin", data: rnd)
try w.add(path: "empty.txt", data: Data())
try w.addDirectory("dir")
expectThrows("unsafe zip path") { try w.add(path: "../evil", data: Data([1])) }
_ = try w.finish()
expectThrows("zip overwrite refused") { _ = try ZipArchiveWriter(creating: zipURL) }
let zr = try ZipArchiveReader(url: zipURL)
check(zr.entries.count == 4 && zr.entry("a/compressible.bin")!.method == 8, "zip entries + deflate used")
check(try zr.data(zr.entry("a/compressible.bin")!) == big && (try zr.data(zr.entry("b/random.bin")!)) == rnd, "zip round trip")
check(try zr.extractAll(to: tmp.appendingPathComponent("unz")) == 3, "extractAll")
var zbytes = try Data(contentsOf: zipURL)
let at = zbytes.range(of: Data("b/random.bin".utf8))!.upperBound + 100
zbytes[at] ^= 0x55
try zbytes.write(to: file("bad.zip"))
let zb = try ZipArchiveReader(url: file("bad.zip"))
expectThrows("CRC mismatch detected") { _ = try zb.data(zb.entry("b/random.bin")!) }
let ext = try ZipArchiveReader(url: samples.appendingPathComponent("YTD_Studio_Import_Test.zip"))
check(!ext.entries.isEmpty, "third-party zip parsed")
for en in ext.entries where !en.isDirectory { check((try? ext.stream(en) { _ in }) != nil, "third-party member \(en.path) CRC ok") }

// MARK: PE / plugins (generated fixtures + optional real files from PE_SAMPLES)
print("== PE / plugins (generated fixtures + optional real files from PE_SAMPLES)")
func makePE(machine: UInt16, pe64: Bool, imports: [String: [String]], clr: Bool = false) -> Data {
    var d = Data(count: 0x600)
    d[0] = 0x4D; d[1] = 0x5A; d.writeUInt32LE(0x80, at: 0x3C)
    d.writeUInt32LE(0x4550, at: 0x80); d.writeUInt16LE(machine, at: 0x84); d.writeUInt16LE(1, at: 0x86)
    let optSize: UInt16 = pe64 ? 240 : 224
    d.writeUInt16LE(optSize, at: 0x94); d.writeUInt16LE(0x2022, at: 0x96)
    let opt = 0x98
    d.writeUInt16LE(pe64 ? 0x20B : 0x10B, at: opt); d.writeUInt16LE(3, at: opt + 68)
    d.writeUInt32LE(16, at: opt + (pe64 ? 108 : 92))
    let dirs = opt + (pe64 ? 112 : 96)
    let sec = opt + Int(optSize)
    d.replaceSubrange(sec..<(sec + 5), with: Data(".text".utf8))
    d.writeUInt32LE(0x400, at: sec + 8); d.writeUInt32LE(0x1000, at: sec + 12); d.writeUInt32LE(0x400, at: sec + 16); d.writeUInt32LE(0x200, at: sec + 20)
    // Import descriptors at RVA 0x1000, names/thunks after.
    var cursor = 0x1000 + (imports.count + 1) * 20
    var strings = Data(), descs: [(Int, Int)] = []
    func rva(_ o: Int) -> Int { 0x200 + o - 0x1000 }
    for (i, (dll, fns)) in imports.sorted(by: { $0.key < $1.key }).enumerated() {
        let thunk = cursor; cursor += (fns.count + 1) * (pe64 ? 8 : 4)
        var fnRVAs: [Int] = []
        for f in fns { fnRVAs.append(cursor); var b = Data([0, 0]); b.append(Data(f.utf8)); b.append(0); d.replaceSubrange(rva(cursor)..<(rva(cursor) + b.count), with: b); cursor += b.count }
        let name = cursor; var nb = Data(dll.utf8); nb.append(0); d.replaceSubrange(rva(cursor)..<(rva(cursor) + nb.count), with: nb); cursor += nb.count
        for (j, f) in fnRVAs.enumerated() { if pe64 { d.writeUInt32LE(UInt32(f), at: rva(thunk) + j * 8) } else { d.writeUInt32LE(UInt32(f), at: rva(thunk) + j * 4) } }
        let base = rva(0x1000 + i * 20)
        d.writeUInt32LE(UInt32(thunk), at: base); d.writeUInt32LE(UInt32(name), at: base + 12); d.writeUInt32LE(UInt32(thunk), at: base + 16)
        descs.append((thunk, name)); _ = strings
    }
    d.writeUInt32LE(0x1000, at: dirs + 8); d.writeUInt32LE(UInt32((imports.count + 1) * 20), at: dirs + 12)
    if clr { // CLR header -> metadata root with version string
        let c = 0x1300, mdr = 0x1340
        d.writeUInt32LE(UInt32(c), at: dirs + 14 * 8); d.writeUInt32LE(72, at: dirs + 14 * 8 + 4)
        d.writeUInt32LE(UInt32(mdr), at: rva(c) + 8); d.writeUInt32LE(1, at: rva(c) + 16) // ILONLY -> AnyCPU
        d.writeUInt32LE(0x424A_5342, at: rva(mdr)); d.writeUInt32LE(12, at: rva(mdr) + 12)
        d.replaceSubrange((rva(mdr) + 16)..<(rva(mdr) + 26), with: Data("v4.0.30319".utf8))
        d.replaceSubrange(0x5A0..<(0x5A0 + 18), with: Data("ScriptHookVDotNet3".utf8))
    }
    return d
}
let asi = PluginScriptAnalyzer.analyzeBinary(name: "Trainer.asi", data: makePE(machine: 0x8664, pe64: true, imports: ["ScriptHookV.dll": ["nativeInit", "nativeCall"], "KERNEL32.dll": ["Sleep"], "LibCustom.dll": ["x"]]))
check(asi.compatible64Bit == true && asi.architecture.contains("x64"), "x64 ASI detected")
check(asi.findings.contains { $0.contains("Script Hook V") } && asi.dependencies.contains("libcustom.dll") && !asi.dependencies.contains("kernel32.dll"), "ASI imports/dependencies")
check(asi.warnings.contains { $0.contains("ScriptHookV.dll is imported") } && asi.warnings.contains { $0.contains("libcustom.dll") }, "missing dependency warnings")
let x86 = PluginScriptAnalyzer.analyzeBinary(name: "Old.asi", data: makePE(machine: 0x14C, pe64: false, imports: ["KERNEL32.dll": ["Sleep"]]))
check(x86.compatible64Bit == false && x86.warnings.contains { $0.contains("64-bit") }, "x86 ASI flagged incompatible")
let net = PluginScriptAnalyzer.analyzeBinary(name: "Script.dll", data: makePE(machine: 0x14C, pe64: false, imports: ["mscoree.dll": ["_CorDllMain"]], clr: true))
check(net.compatible64Bit == true && net.architecture.contains("AnyCPU"), ".NET AnyCPU is 64-bit compatible")
check(net.kind.contains(".NET") && net.findings.contains { $0.contains("v4.0.30319") } && net.dependencies.contains("ScriptHookVDotNet3.dll"), ".NET assembly + SHVDN reference")
check(PluginScriptAnalyzer.analyzeBinary(name: "x.dll", data: Data("not a pe".utf8)).warnings.first?.contains("MZ") == true, "non-PE rejected")
if let extra = ProcessInfo.processInfo.environment["PE_SAMPLES"] {
    for p in extra.split(separator: ":") {
        let u = URL(fileURLWithPath: String(p))
        let r = PluginScriptAnalyzer.analyzeBinary(name: u.lastPathComponent, data: try Data(contentsOf: u))
        print("  real PE \(u.lastPathComponent): \(r.kind) | \(r.architecture) | deps \(r.dependencies) | \(r.findings.filter { $0.contains("runtime") || $0.contains("Exports") })")
        check(r.warnings.allSatisfy { !$0.contains("Not a PE") }, "real PE parses: \(u.lastPathComponent)")
    }
}

// MARK: Scripts / config
print("== Scripts / config")
let cs = PluginScriptAnalyzer.analyzeText(name: "Mod.cs", data: Data("using System;\nusing GTA;\nusing LemonUI;\npublic class Main : Script { public Main() { Tick += (o, e) => { var s = \"}\"; }; } }\n".utf8))
check(cs.findings.contains { $0.contains("Script Hook V .NET") } && cs.findings.contains { $0.contains("Main") } && cs.warnings.isEmpty, "C# script analysis (brace in string ignored)")
let ini = PluginScriptAnalyzer.analyzeText(name: "x.ini", data: Data("[A]\nkey=1\nKey = 2\nbroken line\n[B\n".utf8))
check(ini.warnings.count == 3, "ini duplicate key + bad lines")
check(PluginScriptAnalyzer.analyzeText(name: "x.json", data: Data("{\"etc\": true}".utf8)).warnings.isEmpty, "valid json")
check(!PluginScriptAnalyzer.analyzeText(name: "x.json", data: Data("{bad".utf8)).warnings.isEmpty, "invalid json")
check(PluginScriptAnalyzer.analyzeText(name: "a.lua", data: Data("local m = require(\"menu\")\n".utf8)).dependencies == ["menu"], "lua require")

// MARK: Audio
print("== Audio")
func wav(rate: Int, seconds: Double) -> Data {
    let n = Int(Double(rate) * seconds)
    var d = Data("RIFF".utf8); d.append(Data(count: 4)); d.append(Data("WAVEfmt ".utf8))
    var h = Data(count: 20); h.writeUInt32LE(16, at: 0); h.writeUInt16LE(1, at: 4); h.writeUInt16LE(1, at: 6); h.writeUInt32LE(UInt32(rate), at: 8)
    h.writeUInt32LE(UInt32(rate * 2), at: 12); h.writeUInt16LE(2, at: 16); h.writeUInt16LE(16, at: 18); d.append(h)
    d.append(Data("data".utf8)); var l = Data(count: 4); l.writeUInt32LE(UInt32(n * 2), at: 0); d.append(l); d.append(Data(count: n * 2))
    return d
}
let wr = AudioEngine.inspect(name: "a.wav", data: wav(rate: 96_000, seconds: 0.5))
check(wr.sampleRate == 96_000 && abs((wr.durationSeconds ?? 0) - 0.5) < 0.001 && !wr.warnings.isEmpty, "wav parse + 96 kHz warning")
// AWC: synthetic, laid out per the public CodeWalker description (self-consistency test only).
var awc = Data(count: 16)
awc.writeUInt32LE(0x5441_4441, at: 0); awc.writeUInt16LE(1, at: 4); awc.writeUInt16LE(0, at: 6); awc.writeUInt32LE(1, at: 8)
awc.append(Data(count: 4)); awc.writeUInt32LE(0x1234 | (2 << 29), at: 16)
let fmtOff = 16 + 4 + 16, dataOff = fmtOff + 20, pcm = Data((0..<400).map { UInt8($0 & 0xFF) })
func chunk(_ t: UInt8, _ size: Int, _ off: Int) -> Data { var c = Data(count: 8); let v = UInt64(t) << 56 | UInt64(size) << 28 | UInt64(off); for i in 0..<8 { c[i] = UInt8((v >> UInt64(8 * i)) & 0xFF) }; return c }
awc.append(chunk(0xFA, 20, fmtOff)); awc.append(chunk(0x55, pcm.count, dataOff))
var fmtc = Data(count: 20); fmtc.writeUInt32LE(200, at: 0); fmtc.writeUInt16LE(32_000, at: 8); fmtc[19] = 0
awc.append(fmtc); awc.append(pcm); awc.writeUInt32LE(UInt32(dataOff), at: 12)
let ar = AudioEngine.inspect(name: "x.awc", data: awc)
check(ar.streams.count == 1 && ar.streams[0].id == 0x1234 && ar.streams[0].chunks.count == 2 && ar.sampleRate == 32_000, "AWC tables")
let exported = try AudioEngine.exportPCMWav(awc: awc, stream: ar.streams[0])
check(AudioEngine.inspect(name: "o.wav", data: exported).sampleRate == 32_000 && exported.suffix(400) == pcm, "AWC PCM -> WAV export")
var encrypted = awc; encrypted[0] ^= 0x5A
check(AudioEngine.inspect(name: "x.awc", data: encrypted).warnings.first?.contains("encrypted") == true, "encrypted AWC preserved")
var lying = awc; lying.replaceSubrange(28..<36, with: chunk(0x55, 1 << 20, 10))
check(AudioEngine.inspect(name: "x.awc", data: lying).streams.isEmpty, "out-of-range AWC chunk table refused")

// MARK: RPF nested pipeline (outer mod.json + inner rpf with michael YTD)
print("== RPF nested pipeline (outer mod.json + inner rpf with michael YTD)")
let fixture = samples.appendingPathComponent("RPF7_Unencrypted_Test_Fixture.rpf")
let innerEd = try RPF7ArchiveEditor(url: fixture)
try innerEd.insert("vehshare.ytd", from: mURL)
let innerURL = file("inner.rpf"); try innerEd.rebuild(to: innerURL); innerEd.cleanup()
let outerEd = try RPF7ArchiveEditor(url: fixture)
let modJSON = file("mod.json"); try Data("{\"etc\": true}".utf8).write(to: modJSON)
try outerEd.insert("mod.json", from: modJSON)
try outerEd.insert("x64/mods/assets.rpf", from: innerURL)
let outerURL = file("outer.rpf"); try outerEd.rebuild(to: outerURL); outerEd.cleanup()
let outerSHA = try StudioHash.sha256Hex(of: outerURL)
var po = RPFTexturePipeline.Options(); po.policy = TextureReductionPolicy(maxEdge: 256)
let scan = try RPFTexturePipeline.scan(outerURL, options: po, cancel: CancelFlag()) { _ in }
check(scan.archives.count == 2 && scan.ytds.contains { $0.path.hasSuffix("vehshare.ytd") }, "pipeline scan finds nested YTD")
let pr = try RPFTexturePipeline.optimize(outerURL, outputDirectory: tmp.appendingPathComponent("rpfout"), options: po, cancel: CancelFlag()) { _ in }
check(pr.outputURL != nil && pr.reducedTextures >= 1 && pr.rebuilt.count == 2, "nested pipeline rebuilt both archives")
check(try StudioHash.sha256Hex(of: outerURL) == outerSHA, "source archive untouched")
check(RPF7ArchiveValidator.validate(pr.outputURL!).isEmpty, "output validates")
let reo = try RPF7ArchiveEditor(url: pr.outputURL!)
let innerOut = file("inner-out.rpf"); try reo.extract(reo.find("x64/mods/assets.rpf")!, to: innerOut)
let mj = file("mj"); try reo.extract(reo.find("mod.json")!, to: mj)
check(try Data(contentsOf: mj) == Data("{\"etc\": true}".utf8), "untouched member byte-identical")
let rin = try RPF7ArchiveEditor(url: innerOut)
let yOut = file("y.ytd"); try rin.extract(rin.find("vehshare.ytd")!, to: yOut)
check(try YTDDocument.open(url: yOut, data: Data(contentsOf: yOut)).textures[0].width == 256, "reopened nested YTD reduced")
check(try Data(contentsOf: file("y.ytd")) != mData, "YTD really changed")
reo.cleanup(); rin.cleanup()
let cancelled = CancelFlag(); cancelled.set()
expectThrows("cancellation honoured") { _ = try RPFTexturePipeline.optimize(outerURL, outputDirectory: tmp.appendingPathComponent("c"), options: po, cancel: cancelled) { _ in } }

// MARK: OIV parse, plan, install, rollback
print("== OIV parse, plan, install, rollback")
let assembly = """
<?xml version="1.0" encoding="UTF-8"?>
<package version="2.1" id="{0}" target="Five">
  <metadata><name>Test Pack</name><version><major>1</major><minor>2</minor></version><author><displayName>Tester</displayName></author>
  <description><![CDATA[Demo]]></description></metadata>
  <content>
    <add source="Trainer.asi">Trainer.asi</add>
    <add source="Trainer.asi">Trainer.asi</add>
    <archive path="update\\update.rpf" createIfNotExist="False" type="RPF7">
      <add source="michael.ytd">x64\\textures\\michael.ytd</add>
      <delete>raw.bin</delete>
      <archive path="x64\\mods\\assets.rpf" createIfNotExist="False" type="RPF7">
        <add source="notes.txt">notes.txt</add>
      </archive>
    </archive>
    <text path="dlclist.txt" createIfNotExist="True"><add append="Last">dlcpacks:/testpack/</add></text>
    <xml path="update\\update.rpf\\common\\data\\dlclist.xml"><add xpath="/SMandatoryPacksData/Paths" append="Last"><Item>x</Item></add></xml>
    <add source="missing.dat">missing.dat</add>
  </content>
</package>
"""
let oivURL = file("pack.oiv")
let ow = try ZipArchiveWriter(creating: oivURL)
try ow.add(path: "assembly.xml", data: Data(assembly.utf8))
try ow.add(path: "content/Trainer.asi", data: makePE(machine: 0x8664, pe64: true, imports: ["ScriptHookV.dll": ["nativeInit"]]))
try ow.add(path: "content/michael.ytd", data: mData)
try ow.add(path: "content/notes.txt", data: Data("hello".utf8))
_ = try ow.finish()
let (pkg, pzip) = try OIVPackage.open(oivURL)
check(pkg.name == "Test Pack" && pkg.version == "1.2" && pkg.author == "Tester" && pkg.target == "Five", "OIV metadata")
check(pkg.operations.filter { $0.action == .add }.count == 5 && pkg.operations.contains { $0.action == .delete && $0.target == "raw.bin" }, "OIV operations")
check(pkg.operations.contains { $0.archiveChain == ["update\\update.rpf", "x64\\mods\\assets.rpf"] && $0.target == "notes.txt" }, "nested archive chain")
check(pkg.conflicts.count == 1 && pkg.unsupported.count == 1 && pkg.missingSources().map(\.target) == ["missing.dat"], "conflicts, unsupported, missing sources")
expectThrows("malformed assembly") { _ = try OIVPackage.parse(assembly: Data("<package><content>".utf8)) }
let game = tmp.appendingPathComponent("game", isDirectory: true)
try FileManager.default.createDirectory(at: game.appendingPathComponent("update"), withIntermediateDirectories: true)
try FileManager.default.copyItem(at: outerURL, to: game.appendingPathComponent("update/update.rpf"))
// outer.rpf has raw.bin (from fixture) and x64/mods/assets.rpf.
try Data("dlcpacks:/base/\n".utf8).write(to: game.appendingPathComponent("dlclist.txt"))
let gameSHA = try StudioHash.sha256Hex(of: game.appendingPathComponent("update/update.rpf"))
expectThrows("preflight refuses missing sources") { _ = try OIVInstaller.apply(pkg, zip: pzip, gameRoot: game) }
check(try StudioHash.sha256Hex(of: game.appendingPathComponent("update/update.rpf")) == gameSHA && !FileManager.default.fileExists(atPath: game.appendingPathComponent("Trainer.asi").path), "preflight changed nothing")
var complete = pkg; complete.operations.removeAll { $0.target == "missing.dat" }
let ins = try OIVInstaller.apply(complete, zip: pzip, gameRoot: game)
check(FileManager.default.fileExists(atPath: game.appendingPathComponent("Trainer.asi").path), "loose add")
check(try String(contentsOf: game.appendingPathComponent("dlclist.txt"), encoding: .utf8) == "dlcpacks:/base/\ndlcpacks:/testpack/\n", "text append")
let upd = try RPF7ArchiveEditor(url: game.appendingPathComponent("update/update.rpf"))
check(upd.find("x64/textures/michael.ytd") != nil && upd.find("raw.bin") == nil, "archive add + delete")
let inner2 = file("inner2.rpf"); try upd.extract(upd.find("x64/mods/assets.rpf")!, to: inner2); upd.cleanup()
let in2 = try RPF7ArchiveEditor(url: inner2); check(in2.find("notes.txt") != nil && in2.find("vehshare.ytd") != nil, "nested archive add keeps existing"); in2.cleanup()
check(ins.skipped.contains { $0.0.action == .unsupported } && ins.applied.count == 6, "unsupported reported, supported applied")
try OIVInstaller.rollback(ins)
check(try StudioHash.sha256Hex(of: game.appendingPathComponent("update/update.rpf")) == gameSHA, "rollback restores archive")
check(!FileManager.default.fileExists(atPath: game.appendingPathComponent("Trainer.asi").path), "rollback removes created file")
check(try String(contentsOf: game.appendingPathComponent("dlclist.txt"), encoding: .utf8) == "dlcpacks:/base/\n", "rollback restores text")

// MARK: Universal analysis + optimisation of a ZIP mod
print("== Universal analysis + optimisation of a ZIP mod")
let modZip = file("mod.zip")
let mz = try ZipArchiveWriter(creating: modZip)
try mz.add(path: "stream/michael_de_santa.ytd", file: mURL)
try mz.add(path: "stream/michael_de_santa.ytyp", file: ytypURL)
try mz.add(path: "stream/michael_de_santa.ybn", file: michael.appendingPathComponent("michael_de_santa.ybn"))
try mz.add(path: "stream/copy_of.ybn", file: michael.appendingPathComponent("michael_de_santa.ybn"))
try mz.add(path: "dlc.rpf", file: outerURL)
try mz.add(path: "Trainer.asi", data: makePE(machine: 0x8664, pe64: true, imports: ["ScriptHookV.dll": ["nativeInit"]]))
try mz.add(path: "readme.txt", data: Data("hi".utf8))
_ = try mz.finish()
var uo = UniversalModEngine.Options(); uo.policy = TextureReductionPolicy(maxEdge: 256)
let rep = try UniversalModEngine.analyze(modZip, options: uo)
check(rep.files.contains { $0.path == "stream/michael_de_santa.ytd" && $0.reducibleTextures == 1 }, "analysis: loose YTD reducible")
check(rep.files.contains { $0.path.hasPrefix("dlc.rpf/") && $0.path.hasSuffix("vehshare.ytd") }, "analysis: nested RPF members listed")
check(rep.duplicates.contains { $0.contains("stream/copy_of.ybn") }, "analysis: duplicate detected")
check(rep.files.contains { $0.path.hasSuffix(".ytyp") && $0.dependencies.contains("textureDictionary:michael_de_santa") }, "analysis: ytyp dependency resolved by name")
check(rep.gpuBytesAfter < rep.gpuBytes, "analysis: estimated GPU saving")
check(rep.markdown.contains("Estimated texture GPU memory"), "markdown report")
let modSHA = try StudioHash.sha256Hex(of: modZip)
let opt = try UniversalModEngine.optimize(modZip, outputDirectory: tmp.appendingPathComponent("modout"), options: uo)
check(opt.outputURL?.pathExtension == "zip" && Set(opt.changedFiles) == ["stream/michael_de_santa.ytd", "dlc.rpf"], "optimise: changed files")
check(try StudioHash.sha256Hex(of: modZip) == modSHA, "optimise: input untouched")
let oz = try ZipArchiveReader(url: opt.outputURL!)
check(oz.entries.count == 7, "optimise: every file exported")
check(try oz.data(oz.entry("stream/michael_de_santa.ybn")!) == (try Data(contentsOf: michael.appendingPathComponent("michael_de_santa.ybn"))), "optimise: collision byte-identical")
let oy = try oz.data(oz.entry("stream/michael_de_santa.ytd")!)
check(try YTDDocument.open(url: mURL, data: oy).textures[0].width == 256, "optimise: YTD reduced and parses")
var noopOpts = UniversalModEngine.Options(); noopOpts.policy.convertOpaqueDXT5 = false
let noop = try UniversalModEngine.optimize(modZip, outputDirectory: tmp.appendingPathComponent("noop"), options: noopOpts)
check(noop.outputURL == nil, "optimise: nothing written when nothing changes")

// Folder input -> ZIP output with the same layout.
let folderOpt = try UniversalModEngine.optimize(michael, outputDirectory: tmp.appendingPathComponent("folderout"), options: uo)
check(folderOpt.outputURL?.lastPathComponent == "Michael_De_Santa_Character_optimized.zip" && folderOpt.changedFiles == ["michael_de_santa.ytd"], "folder optimise -> zip")
check(try ZipArchiveReader(url: folderOpt.outputURL!).entries.count == 4, "folder zip holds every file")

// ZIP ▸ folder ▸ OIV ▸ content/*.ytd (the layout of typical "blood" / texture OIV mods).
print("== Nested OIV packages inside a ZIP")
let oivZip = file("oivmod.zip")
let oz2 = try ZipArchiveWriter(creating: oivZip)
try oz2.add(path: "Blood Mod 2.2/Blood Mod.oiv", file: oivURL)
try oz2.add(path: "Blood Mod 2.2/Uninstaller Blood Mod.oiv", file: oivURL)
try oz2.add(path: "Blood Mod 2.2/readme.txt", data: Data("install with OpenIV".utf8))
_ = try oz2.finish()
let oivRep = try UniversalModEngine.analyze(oivZip, options: uo)
check(oivRep.files.contains { $0.path == "Blood Mod 2.2/Blood Mod.oiv/content/michael.ytd" && $0.reducibleTextures == 1 }, "OIV in ZIP: content textures analysed")
check(oivRep.reducibleTextures == 2 && oivRep.gpuBytesAfter < oivRep.gpuBytes, "OIV in ZIP: both packages counted")
let oivSHA = try StudioHash.sha256Hex(of: oivZip)
let oivOpt = try UniversalModEngine.optimize(oivZip, outputDirectory: tmp.appendingPathComponent("oivout"), options: uo)
check(try StudioHash.sha256Hex(of: oivZip) == oivSHA, "OIV in ZIP: input untouched")
check(oivOpt.changedFiles.contains("Blood Mod 2.2/Blood Mod.oiv") && oivOpt.changedFiles.contains("Blood Mod 2.2/Blood Mod.oiv/content/michael.ytd"), "OIV in ZIP: package rebuilt")
let outer = try ZipArchiveReader(url: oivOpt.outputURL!)
check(outer.entries.filter { !$0.isDirectory }.map(\.path).sorted() == ["Blood Mod 2.2/Blood Mod.oiv", "Blood Mod 2.2/Uninstaller Blood Mod.oiv", "Blood Mod 2.2/readme.txt"], "OIV in ZIP: same layout")
let rebuiltOIV = file("rebuilt.oiv")
try outer.data(outer.entry("Blood Mod 2.2/Blood Mod.oiv")!).write(to: rebuiltOIV)
let (rpkg, rzip) = try OIVPackage.open(rebuiltOIV)
check(rpkg.name == pkg.name && rpkg.operations.count == pkg.operations.count, "OIV in ZIP: rebuilt assembly parses identically")
check(try rzip.data(rzip.entry("assembly.xml")!) == Data(assembly.utf8), "OIV in ZIP: assembly.xml byte-identical")
check(try rzip.data(rzip.entry("content/Trainer.asi")!) == (try pzip.data(pzip.entry("content/Trainer.asi")!)), "OIV in ZIP: plugin byte-identical")
check(try YTDDocument.open(url: mURL, data: rzip.data(rzip.entry("content/michael.ytd")!)).textures[0].width == 256, "OIV in ZIP: texture reduced and parses")
check(try outer.data(outer.entry("Blood Mod 2.2/readme.txt")!) == Data("install with OpenIV".utf8), "OIV in ZIP: loose file byte-identical")
// A lone .oiv is also accepted directly.
let loneOpt = try UniversalModEngine.optimize(oivURL, outputDirectory: tmp.appendingPathComponent("loneout"), options: uo)
let loneOps = try OIVPackage.open(loneOpt.outputURL!).0.operations.count
check(loneOpt.outputURL?.pathExtension == "oiv" && loneOps == pkg.operations.count, "single OIV optimise -> OIV")

// MARK: Loose DDS textures and accounting
print("== Loose DDS reduction")
func makeDDS(width: Int, height: Int, mips: Int, fourCC: UInt32? = nil, rgba32: Bool = false, dxgi: UInt32? = nil, cube: Bool = false, fill: UInt8 = 0x5A) -> Data {
    func le(_ v: UInt32) -> [UInt8] { (0..<4).map { UInt8((v >> UInt32(8 * $0)) & 0xFF) } }
    var h = [UInt8](repeating: 0, count: 128)
    func put(_ o: Int, _ v: UInt32) { h.replaceSubrange(o..<(o + 4), with: le(v)) }
    put(0, 0x20534444); put(4, 124); put(8, 0x1 | 0x2 | 0x4 | 0x1000 | (mips > 1 ? 0x20000 : 0) | 0x80000)
    put(12, UInt32(height)); put(16, UInt32(width)); put(28, UInt32(mips)); put(76, 32)
    let code: UInt32
    if let dxgi { put(80, 0x4); put(84, 0x30315844); code = dxgi == 98 ? 0x20374342 : 0x35545844 }
    else if rgba32 { put(80, 0x41); put(88, 32); put(92, 0x00FF0000); put(96, 0x0000FF00); put(100, 0x000000FF); put(104, 0xFF000000); code = 21 }
    else { put(80, 0x4); put(84, fourCC!); code = fourCC! }
    put(108, 0x1000 | (mips > 1 ? 0x400008 : 0)); if cube { put(112, 0x200 | 0xFC00) }
    var d = Data(h)
    if let dxgi { d += Data(le(dxgi) + le(3) + le(0) + le(1) + le(0)) }
    let n = TextureFormatInfo.chainBytes(format: code, width: width, height: height, mips: mips)!
    d += Data(repeating: fill, count: n)
    return d
}
var ddsPolicy = TextureReductionPolicy(maxEdge: 256); ddsPolicy.resample = true
let ddsMips = makeDDS(width: 1024, height: 512, mips: 11, fourCC: 0x35545844)
let rm = try DDSTextureReducer.reduce(ddsMips, name: "blood_decal.dds", policy: ddsPolicy)!
let pm = DDSTexture.parse(rm.data)!
check(pm.width == 256 && pm.height == 128 && pm.mipCount == 9 && rm.data.count == 128 + TextureFormatInfo.chainBytes(format: 0x35545844, width: 256, height: 128, mips: 9)!, "DDS DXT5 with mips: largest levels dropped")
check(rm.data.suffix(64) == ddsMips.suffix(64), "DDS mip drop keeps the smaller levels byte-identical")
let ddsSingle = makeDDS(width: 512, height: 512, mips: 1, fourCC: 0x31545844)
let rs = try DDSTextureReducer.reduce(ddsSingle, name: "splat.dds", policy: ddsPolicy)!
check(DDSTexture.parse(rs.data)!.width == 256 && rs.data.count == 128 + 256 * 256 / 2, "DDS DXT1 without mips: resized")
var noResize = ddsPolicy; noResize.resample = false
check(try DDSTextureReducer.reduce(ddsSingle, name: "splat.dds", policy: noResize) == nil, "DDS without mips kept when resizing is off")
var rgba = makeDDS(width: 64, height: 64, mips: 1, rgba32: true, fill: 0)
for i in stride(from: 128, to: rgba.count, by: 8) { rgba[i] = 200 }   // every other pixel's first channel = 200
var smallPolicy = TextureReductionPolicy(maxEdge: 32); smallPolicy.resample = true; smallPolicy.minEdge = 8
let rr = try DDSTextureReducer.reduce(rgba, name: "ui.dds", policy: smallPolicy)!
// Colour is averaged in linear light (sRGB 200 and 0 average to 146, not 100), and texels whose alpha is 0 keep their
// colour (straight average) instead of turning black.
check(DDSTexture.parse(rr.data)!.width == 32 && rr.data.count == 128 + 32 * 32 * 4 && abs(Int(rr.data[128]) - 146) <= 1,
      "DDS A8R8G8B8 without mips: averaged in linear light, colour kept under zero alpha (\(rr.data[128]))")
let dx10 = makeDDS(width: 512, height: 512, mips: 10, dxgi: 77)
check(DDSTexture.parse(try DDSTextureReducer.reduce(dx10, name: "x.dds", policy: ddsPolicy)!.data)!.width == 256, "DDS DX10 header BC3 reduced")
let bc7 = makeDDS(width: 512, height: 512, mips: 1, dxgi: 98)
check(try DDSTextureReducer.reduce(bc7, name: "x.dds", policy: ddsPolicy) == nil, "BC7 without mips kept (no encoder)")
check(try DDSTextureReducer.reduce(makeDDS(width: 512, height: 512, mips: 10, fourCC: 0x35545844, cube: true), name: "sky.dds", policy: ddsPolicy) == nil, "cube map kept")
check(try DDSTextureReducer.reduce(makeDDS(width: 128, height: 128, mips: 8, fourCC: 0x35545844), name: "small.dds", policy: ddsPolicy) == nil, "DDS within limit kept")

// A mod with loose DDS + RPF: totals must be non-zero and the RPF's saving must be counted.
check(opt.gpuBytesBefore > 0 && opt.gpuBytesAfter < opt.gpuBytesBefore && opt.texturesReduced >= 2, "optimise: GPU totals include textures reduced inside RPF archives")
let ddsZip = file("ddsmod.zip")
let dz = try ZipArchiveWriter(creating: ddsZip)
try dz.add(path: "textures/blood_decal.dds", data: ddsMips)
try dz.add(path: "textures/splat.dds", data: ddsSingle)
try dz.add(path: "textures/bc7.dds", data: bc7)
_ = try dz.finish()
var ddsOpts = UniversalModEngine.Options(); ddsOpts.policy = ddsPolicy
let ddsRep = try UniversalModEngine.analyze(ddsZip, options: ddsOpts)
check(ddsRep.reducibleTextures == 2 && ddsRep.gpuBytes > ddsRep.gpuBytesAfter, "analysis: loose DDS counted")
let ddsOpt = try UniversalModEngine.optimize(ddsZip, outputDirectory: tmp.appendingPathComponent("ddsout"), options: ddsOpts)
check(ddsOpt.texturesReduced == 2 && ddsOpt.texturesSeen == 3 && ddsOpt.gpuBytesAfter < ddsOpt.gpuBytesBefore, "optimise: loose DDS reduced, totals non-zero")
check(ddsOpt.items.contains { $0.path == "textures/bc7.dds" && $0.status == .unchanged && !$0.notes.isEmpty }, "optimise: reason recorded for kept file")
check(ddsOpt.outputBytes < ddsOpt.inputBytes, "optimise: output ZIP smaller than input ZIP")

// MARK: Opaque DXT5 -> DXT1 (identical decode)
print("== Opaque DXT5 -> DXT1 conversion")
func decodeColorBlock(_ b: [UInt8], _ o: Int, fourColor: Bool?) -> [[Int]] {
    let c0 = Int(b[o]) | Int(b[o + 1]) << 8, c1 = Int(b[o + 2]) | Int(b[o + 3]) << 8
    func rgb(_ c: Int) -> [Int] {
        let r: Int = ((c >> 11) & 31) * 255 / 31
        let g: Int = ((c >> 5) & 63) * 255 / 63
        let b: Int = (c & 31) * 255 / 31
        return [r, g, b]
    }
    let a = rgb(c0), z = rgb(c1)
    let four = fourColor ?? (c0 > c1)
    var pal: [[Int]] = [a + [255], z + [255]]
    if four {
        var p2: [Int] = [], p3: [Int] = []
        for k in 0..<3 { p2.append((2 * a[k] + z[k]) / 3); p3.append((a[k] + 2 * z[k]) / 3) }
        pal.append(p2 + [255]); pal.append(p3 + [255])
    } else {
        var p2: [Int] = []
        for k in 0..<3 { p2.append((a[k] + z[k]) / 2) }
        pal.append(p2 + [255]); pal.append([0, 0, 0, 0])
    }
    let idx = Int(b[o + 4]) | Int(b[o + 5]) << 8 | Int(b[o + 6]) << 16 | Int(b[o + 7]) << 24
    return (0..<16).map { pal[(idx >> (2 * $0)) & 3] }
}
var rng = SystemRandomNumberGenerator()
var dxt5Blocks = [UInt8]()
for i in 0..<512 {
    var blk = [UInt8](repeating: 0, count: 16)
    blk[0] = 255; blk[1] = 255                                          // a0 == a1 == 255, indices 0 -> opaque
    for k in 8..<16 { blk[k] = UInt8.random(in: 0...255, using: &rng) }
    if i % 7 == 0 { blk[10] = blk[8]; blk[11] = blk[9] }                 // c0 == c1 case
    if i % 5 == 0 { blk[0] = 255; blk[1] = 10; for k in 2..<8 { blk[k] = 0 } } // a0 > a1, all indices 0 -> 255
    dxt5Blocks += blk
}
let d5 = Data(dxt5Blocks)
check(TextureReduction.dxt5IsOpaque(d5), "opaque DXT5 detected")
let d1 = [UInt8](TextureReduction.dxt5ToDXT1(d5))
var identical = d1.count == d5.count / 2
for i in 0..<512 where identical {
    let before = decodeColorBlock(dxt5Blocks, i * 16 + 8, fourColor: true)    // DXT5 colour is always 4-colour
    let after = decodeColorBlock(d1, i * 8, fourColor: nil)
    identical = before == after
}
check(identical, "DXT1 output decodes to identical RGBA for all 512 random blocks (incl. swapped and equal endpoints)")
var notOpaque = dxt5Blocks; notOpaque[2] = 0b110   // a0 == a1 == 255 -> 6-value mode: index 6 decodes to alpha 0
check(!TextureReduction.dxt5IsOpaque(Data(notOpaque)), "alpha index 6 in 6-value mode detected as transparent")
var halfAlpha = dxt5Blocks; halfAlpha[0] = 128; halfAlpha[1] = 128
check(!TextureReduction.dxt5IsOpaque(Data(halfAlpha)), "alpha 128 detected as transparent")
// DDS path: opaque DXT5 within the size limit is converted; a transparent one is not.
func ddsWith(_ body: [UInt8], w: Int, h: Int) -> Data { var d = makeDDS(width: w, height: h, mips: 1, fourCC: 0x35545844); d.replaceSubrange(128..<d.count, with: body); return d }
var convPolicy = TextureReductionPolicy(maxEdge: 2048); convPolicy.convertOpaqueDXT5 = true
let opaqueDDS = ddsWith(Array(dxt5Blocks.prefix(256 * 16)), w: 64, h: 64)
let conv = try DDSTextureReducer.reduce(opaqueDDS, name: "diffuse.dds", policy: convPolicy)
check(conv?.converted == true && DDSTexture.parse(conv!.data)?.format == 0x31545844 && conv!.data.count == 128 + 256 * 8, "DDS opaque DXT5 -> DXT1, half size")
check(try DDSTextureReducer.reduce(ddsWith(Array(halfAlpha.prefix(256 * 16)), w: 64, h: 64), name: "glass.dds", policy: convPolicy) == nil, "DDS with real alpha keeps DXT5")
// YTD path: every DXT5 texture of the real sample is checked for opacity; converted ones must re-parse as DXT1.
let mDoc = try YTDDocument.open(url: mURL, data: mData)
let opaqueIDs = mDoc.textures.filter { $0.format == 0x35545844 && TextureReduction.dxt5IsOpaque($0.data) }.map(\.id)
if opaqueIDs.isEmpty {
    print("  note: the real sample has no opaque DXT5 texture; YTD conversion exercised only via synthetic data")
} else {
    let r = try mDoc.reduceTextures(policy: convPolicy)
    let re = try YTDDocument.open(url: mURL, data: r.data)
    check(opaqueIDs.allSatisfy { id in re.textures.first { $0.id == id }?.format == 0x31545844 }, "YTD: opaque DXT5 textures re-parse as DXT1")
    check(zip(mDoc.textures, re.textures).allSatisfy { opaqueIDs.contains($0.0.id) || $0.0.data == $0.1.data }, "YTD: other textures byte-identical")
}

// MARK: Size accounting and robustness
print("== Size accounting, corrupt / empty / misleading files, failure isolation")
let mixZip = file("mixed.zip")
let mx = try ZipArchiveWriter(creating: mixZip)
try mx.add(path: "tiny.txt", data: Data(repeating: 0x41, count: 37))
try mx.add(path: "empty.ini", data: Data())
try mx.add(path: "broken.ytd", data: Data([0x52, 0x53, 0x43, 0x37]) + Data(repeating: 0xEE, count: 600))
try mx.add(path: "really_a_png.ytd", data: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) + Data(repeating: 1, count: 100))
try mx.add(path: "fake.dds", data: Data("not a dds".utf8))
try mx.add(path: "good/blood_decal.dds", data: ddsMips)
try mx.add(path: "good/michael.ytd", data: mData)
_ = try mx.finish()
var mixOpts = UniversalModEngine.Options(); mixOpts.policy.maxEdge = 256
let mix = try UniversalModEngine.optimize(mixZip, outputDirectory: tmp.appendingPathComponent("mixout"), options: mixOpts)
func item(_ p: String) -> UniversalModEngine.ItemResult? { mix.items.first { $0.path == p } }
check(item("tiny.txt")?.bytesBefore == 37 && item("tiny.txt")?.bytesAfter == 37 && item("tiny.txt")?.status == .unchanged, "37-byte file measured exactly (never 0)")
check(item("empty.ini")?.bytesBefore == 0 && item("empty.ini")?.status == .unchanged, "empty file measured as 0 and unchanged")
check(item("broken.ytd")?.status == .skipped && item("really_a_png.ytd")?.status == .skipped && item("fake.dds")?.status == .skipped, "corrupt / misleading files skipped, not optimised")
check(item("good/blood_decal.dds")?.status == .optimized && item("good/michael.ytd")?.status != .failed, "valid files still optimised next to broken ones")
check(mix.inputBytes == StudioFiles.size(mixZip) && mix.outputBytes == StudioFiles.size(mix.outputURL!), "totals are the real input/output file sizes")
check(mix.savedBytes == mix.inputBytes - mix.outputBytes && abs(mix.savedPercent - Double(mix.savedBytes) / Double(mix.inputBytes) * 100) < 1e-9, "saved bytes and percent computed from measured sizes")
check(mix.count(.optimized) + mix.count(.partial) == mix.changedFiles.count, "optimised count matches changed files (skipped/failed never counted)")
let mixOut = try ZipArchiveReader(url: mix.outputURL!)
check(Set(mixOut.entries.filter { !$0.isDirectory }.map(\.path)) == Set(mix.items.map(\.path)), "no file disappeared from the export")
check(try mixOut.data(mixOut.entry("broken.ytd")!) == Data([0x52, 0x53, 0x43, 0x37]) + Data(repeating: 0xEE, count: 600), "skipped file exported byte-for-byte")

// Lossless RSC7 recompression: output inflates to identical resource bytes, collision data untouched in meaning.
var rcOpts = UniversalModEngine.Options(); rcOpts.recompressResources = true; rcOpts.policy.convertOpaqueDXT5 = false
let rcZip = file("rc.zip"); let rcw = try ZipArchiveWriter(creating: rcZip)
let ybnData = try Data(contentsOf: michael.appendingPathComponent("michael_de_santa.ybn"))
try rcw.add(path: "x.ybn", data: ybnData); _ = try rcw.finish()
let rc = try UniversalModEngine.optimize(rcZip, outputDirectory: tmp.appendingPathComponent("rcout"), options: rcOpts)
if let out = rc.outputURL {
    let z = try ZipArchiveReader(url: out); let nb = try z.data(z.entry("x.ybn")!)
    let inflatedNew = try YTDDocument.inflateRaw(nb.subdata(in: 16..<nb.count))
    let inflatedOld = try YTDDocument.inflateRaw(ybnData.subdata(in: 16..<ybnData.count))
    check(nb.count < ybnData.count && inflatedNew == inflatedOld, "RSC7 recompression is lossless and smaller")
} else {
    check(rc.items.first?.status == .unchanged, "RSC7 already optimally compressed: kept unchanged")
}

// 100 MB archive: sizes measured from disk, savings computed exactly.
print("== 100 MB archive size accounting")
let big100Zip = file("big100.zip")
let bw100 = try ZipArchiveWriter(creating: big100Zip)
var noise = [UInt8](repeating: 0, count: 100 << 20)
var x: UInt64 = 0x9E3779B97F4A7C15
for i in stride(from: 0, to: noise.count, by: 8) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; withUnsafeBytes(of: x) { for k in 0..<8 { noise[i + k] = $0[k] } } }
try bw100.add(path: "audio/stream.awc", data: Data(noise), compress: false)
try bw100.add(path: "stream/michael.ytd", data: mData)
_ = try bw100.finish()
var big100Opts = UniversalModEngine.Options(); big100Opts.policy.maxEdge = 256
let big100 = try UniversalModEngine.optimize(big100Zip, outputDirectory: tmp.appendingPathComponent("bigout"), options: big100Opts)
check(big100.inputBytes == StudioFiles.size(big100Zip) && big100.inputBytes > 100 << 20, "100 MB source measured from disk")
check(big100.items.first { $0.path == "audio/stream.awc" }?.bytesBefore == Int64(100 << 20), "inner 100 MiB member measured exactly")
check(big100.outputURL != nil && big100.outputBytes == StudioFiles.size(big100.outputURL!) && big100.outputBytes < big100.inputBytes, "output measured after writing and smaller")
check(big100.savedBytes == big100.inputBytes - big100.outputBytes, "saved bytes exact on a 100 MB archive")
check(big100.items.first { $0.path == "audio/stream.awc" }?.status == .unchanged, "audio kept unchanged (not counted as optimised)")
noise = []

// MARK: Graphics-memory budget + lower-resolution copies (Realistic-Blood-FX-style download, synthetic layout)
print("== Graphics memory budget and lower-resolution alternatives")
check(TextureUseCategory.classify("update/update.rpf/x64/textures/fxdecal.ytd") == .bloodDecal, "fxdecal.ytd classified as blood/decal")
check(TextureUseCategory.classify("x64/vehicles.rpf/adder.ytd") == .vehicle && TextureUseCategory.classify("weapons/w_pi_pistol.ytd") == .weapon
      && TextureUseCategory.classify("streamedpeds/a_m_y_hipster_01.ytd") == .ped, "vehicle / weapon / ped classified")
var noConvert = TextureReductionPolicy(maxEdge: 16384); noConvert.resample = true
let fullDoc = try YTDDocument.open(url: mURL, data: mData)
let fullBytes = GraphicsBudget.estimatedBytes(fullDoc)
var lowPolicy = TextureReductionPolicy(maxEdge: 256); lowPolicy.resample = true
let lowData = try fullDoc.reduceTextures(policy: lowPolicy).data
let lowBytes = GraphicsBudget.estimatedBytes(try YTDDocument.open(url: mURL, data: lowData))
check(lowBytes < fullBytes, "fixture: lower-resolution copy is smaller (\(GraphicsBudget.mb(fullBytes)) vs \(GraphicsBudget.mb(lowBytes)))")
let bfxAssembly = """
<?xml version="1.0" encoding="UTF-8"?>
<package version="2.1" id="{1}" target="Five">
  <metadata><name>Blood FX Test</name><version><major>1</major><minor>0</minor></version><author><displayName>Tester</displayName></author></metadata>
  <content>
    <archive path="update\\update.rpf" createIfNotExist="False" type="RPF7">
      <add source="fxdecal.ytd">x64\\textures\\fxdecal.ytd</add>
    </archive>
  </content>
</package>
"""
func makeBFX(_ name: String, ytd: Data) throws -> URL {
    let u = file(name); let w = try ZipArchiveWriter(creating: u)
    try w.add(path: "assembly.xml", data: Data(bfxAssembly.utf8)); try w.add(path: "content/fxdecal.ytd", data: ytd); _ = try w.finish(); return u
}
let fullOIV = try makeBFX("bfx_full.oiv", ytd: mData)
let bfxZip = file("bloodfx_download.zip")
let bz = try ZipArchiveWriter(creating: bfxZip)
try bz.add(path: "Blood FX/Blood FX.oiv", file: fullOIV)
try bz.add(path: "Blood FX/Lower resolution/1K/fxdecal.ytd", data: lowData)
_ = try bz.finish()
var bOpts = UniversalModEngine.Options(); bOpts.policy = noConvert
bOpts.budget.perFileBytes = (fullBytes + lowBytes) / 2
let bRep = try UniversalModEngine.analyze(bfxZip, options: bOpts)
let target = bRep.files.first { $0.path == "Blood FX/Blood FX.oiv/content/fxdecal.ytd" }
check(target?.overBudget == true && target?.fitsAfter == true && target?.alternativePath == "Blood FX/Lower resolution/1K/fxdecal.ytd", "analysis: over budget, lower-resolution copy found, fits after")
check(target?.warnings.contains { $0.contains("needs") && $0.contains("graphics memory") } == true, "analysis: graphics-memory warning before the mod reaches the game")
check(bRep.overBudgetFiles.count == 1 && bRep.stillOverBudgetFiles.isEmpty, "analysis: 1 over budget, 0 after")
let bOpt = try UniversalModEngine.optimize(bfxZip, outputDirectory: tmp.appendingPathComponent("bfxout"), options: bOpts)
check(bOpt.overBudgetBefore == 1 && bOpt.overBudgetAfter == 0 && bOpt.alternativesUsed == 1, "optimise: alternative used, nothing left over budget")
let bOut = try ZipArchiveReader(url: bOpt.outputURL!)
let rebuiltBFX = file("bfx_rebuilt.oiv"); try bOut.data(bOut.entry("Blood FX/Blood FX.oiv")!).write(to: rebuiltBFX)
let (bPkg, bPZip) = try OIVPackage.open(rebuiltBFX)
check(try bPZip.data(bPZip.entry("content/fxdecal.ytd")!) == lowData, "optimise: OIV content is the download's lower-resolution file, byte-for-byte")
check(try bPZip.data(bPZip.entry("assembly.xml")!) == Data(bfxAssembly.utf8) && bPkg.operations.first?.target.lowercased().hasSuffix("fxdecal.ytd") == true, "optimise: assembly.xml and install target unchanged")
check(try bOut.data(bOut.entry("Blood FX/Lower resolution/1K/fxdecal.ytd")!) == lowData, "optimise: the lower-resolution file itself stays in the download")
check(try ZipArchiveReader(url: bfxZip).data(ZipArchiveReader(url: bfxZip).entry("Blood FX/Blood FX.oiv")!) == (try Data(contentsOf: fullOIV)), "original download untouched (recoverable)")

// No lower-resolution copy: downscale until the budget is met, then recalculate from the written file.
let soloZip = file("bloodfx_solo.zip")
let sz = try ZipArchiveWriter(creating: soloZip); try sz.add(path: "Blood FX.oiv", file: fullOIV); _ = try sz.finish()
var sOpts = bOpts; sOpts.budget.perFileBytes = lowBytes
let sOpt = try UniversalModEngine.optimize(soloZip, outputDirectory: tmp.appendingPathComponent("soloout"), options: sOpts)
check(sOpt.overBudgetBefore == 1 && sOpt.overBudgetAfter == 0 && sOpt.alternativesUsed == 0, "no alternative: downscaled to fit the budget")
let sOut = try ZipArchiveReader(url: sOpt.outputURL!)
let soloOIV = file("solo_rebuilt.oiv"); try sOut.data(sOut.entry("Blood FX.oiv")!).write(to: soloOIV)
let (_, soloZ) = try OIVPackage.open(soloOIV)
let soloDoc = try YTDDocument.open(url: mURL, data: soloZ.data(soloZ.entry("content/fxdecal.ytd")!))
check(GraphicsBudget.estimatedBytes(soloDoc) <= lowBytes && soloDoc.textures.map(\.name) == fullDoc.textures.map(\.name), "re-parsed output fits the budget and keeps every texture name")
check(zip(soloDoc.textures, fullDoc.textures).contains { max($0.0.width, $0.0.height) < max($0.1.width, $0.1.height) }, "texture dimensions actually changed")

// A copy with the same file name but different texture names is never used (second real sample YTD).
let otherYTD = try Data(contentsOf: samples.appendingPathComponent("04_a_sext_stripperinfernus.ytd"))
let otherNames = Set(try YTDDocument.open(url: mURL, data: otherYTD).textures.map { $0.name.lowercased() })
check(otherNames != Set(fullDoc.textures.map { $0.name.lowercased() }), "fixture: second sample has different texture names")
let mmZip = file("mismatch.zip"); let mmw = try ZipArchiveWriter(creating: mmZip)
try mmw.add(path: "a/fxdecal.ytd", data: mData); try mmw.add(path: "b/fxdecal.ytd", data: otherYTD); _ = try mmw.finish()
var mmOpts = bOpts; mmOpts.budget.perFileBytes = 1   // everything over budget: an alternative would be taken if allowed
let mm = try UniversalModEngine.analyze(mmZip, options: mmOpts)
let mmA = mm.files.first { $0.path == "a/fxdecal.ytd" }
check(mmA?.alternativePath == nil && mmA?.details.contains { $0.contains("different texture names") } == true, "copy with different texture names rejected and reported")

// Per-category limit applied inside an RPF (vehicle category only).
var catOpts = UniversalModEngine.Options(); catOpts.policy = noConvert; catOpts.budget.categoryMaxEdge[.vehicle] = 64
let catOpt = try UniversalModEngine.optimize(modZip, outputDirectory: tmp.appendingPathComponent("catout"), options: catOpts)
check(catOpt.changedFiles.contains("dlc.rpf") && !catOpt.changedFiles.contains("stream/michael_de_santa.ytd"), "vehicle limit reduces vehshare.ytd inside the RPF and leaves the character YTD alone")


// MARK: Declared graphics memory (RSC7 page flags) — the number the game checks
print("== Declared graphics memory: page layout packer")
do {
    for sizes in [[349_520], [21_840], [5_592_400, 1_398_128, 699_064, 87_440], Array(repeating: 70_000, count: 300), [1], [32 << 20, 8 << 20, 3]] {
        guard let l = RSC7PageLayout.pack(sizes) else { check(false, "pack \(sizes.count) blocks"); continue }
        check(YTDDocument.resourceSizeFromFlags(l.flags) == l.totalBytes, "flags decode to the packed size (\(sizes.count) blocks)")
        let spans = zip(l.offsets, sizes).map { ($0, $0 + $1) }.sorted { $0.0 < $1.0 }
        check(zip(spans, spans.dropFirst()).allSatisfy { $0.1 <= $1.0 } && spans.last!.1 <= l.totalBytes && l.offsets.allSatisfy { $0 % 256 == 0 },
              "blocks do not overlap, are aligned and fit (\(sizes.count) blocks)")
        // Every block stays inside one page: rebuild the page boundaries from the flags.
        let shift = Int(l.flags & 0xF), base = 0x200 << shift
        var bounds: [Int] = [0]
        for (i, m) in RSC7PageLayout.multipliers.enumerated() {
            let c = Int((l.flags >> RSC7PageLayout.countShifts[i]) & UInt32([1, 3, 15, 63, 127, 1, 1, 1, 1][i]))
            for _ in 0..<c { bounds.append(bounds.last! + base * m) }
        }
        check(spans.allSatisfy { sp in bounds.contains { $0 <= sp.0 && sp.1 <= (bounds.first { $0 > sp.0 } ?? Int.max) } }, "no block crosses a page boundary (\(sizes.count) blocks)")
        let need = sizes.reduce(0, +)
        check(l.totalBytes >= need && l.totalBytes <= max(need * 2, 0x2000) + (sizes.max()! ), "packed size is close to the data size (\(need) → \(l.totalBytes))")
    }
}

// Synthetic "Blood of the Fallen"-style fxdecal.ytd: several big alpha decals, a normal map, a single-mip FX
// texture and an unknown-format texture, laid out with minimal pages (so any saving below is real).
struct SynthTex { let name: String; let w: Int; let h: Int; let format: UInt32; let mips: Int; var splat = false }
/// Original synthetic blood splat (no third-party art): an opaque dark-red blob with a droplet on a fully transparent
/// background, encoded per texel as DXT5 (8-alpha mode 255/0) or DXT1 punch-through (3-colour mode, index 3 = clear).
func splatLevel(format: UInt32, w: Int, h: Int, seed: UInt64) -> [UInt8] {
    var out: [UInt8] = []
    var rng = seed | 1
    func inside(_ x: Double, _ y: Double) -> Bool {
        let d1 = (x - 0.45) * (x - 0.45) + (y - 0.5) * (y - 0.5), d2 = (x - 0.78) * (x - 0.78) + (y - 0.28) * (y - 0.28)
        return d1 < 0.30 * 0.30 || d2 < 0.08 * 0.08
    }
    for by in 0..<max(1, h / 4) {
        for bx in 0..<max(1, w / 4) {
            var alphaBits: UInt64 = 0, colourBits: UInt32 = 0
            for i in 0..<16 {
                let x = (Double(bx * 4 + i % 4) + 0.5) / Double(w), y = (Double(by * 4 + i / 4) + 0.5) / Double(h)
                rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
                let shade = UInt32(rng & 1)
                if format == 0x35545844 {
                    alphaBits |= UInt64(inside(x, y) ? 0 : 1) << UInt64(3 * i)
                    colourBits |= shade << UInt32(2 * i)
                } else {
                    colourBits |= (inside(x, y) ? shade : 3) << UInt32(2 * i)
                }
            }
            if format == 0x35545844 {
                out += [255, 0] + (0..<6).map { UInt8(truncatingIfNeeded: alphaBits >> UInt64(8 * $0)) }
                out += [0x00, 0x78, 0x00, 0x38]   // c0 = dark red > c1 (4-colour mode)
            } else {
                out += [0x00, 0x38, 0x00, 0x78]   // c0 < c1: 3-colour mode with transparency
            }
            out += (0..<4).map { UInt8(truncatingIfNeeded: colourBits >> UInt32(8 * $0)) }
        }
    }
    return out
}
func synthYTD(_ texs: [SynthTex], padGraphicsTo: Int? = nil) throws -> Data {
    let tmpl = m.resourceData.subdata(in: m.textures[0].metadataOffset ..< m.textures[0].metadataOffset + 0x90)
    let n = texs.count
    let hashAt = 0x40, listAt = 0x40 + ((n * 4 + 15) / 16) * 16
    let structAt = listAt + ((n * 8 + 15) / 16) * 16
    var namesAt = structAt + n * 0x90
    let pageMapAt = namesAt + n * 64
    var sys = Data(count: pageMapAt + 16 + 8 * 129)
    sys.replaceSubrange(0..<0x40, with: m.resourceData.subdata(in: 0..<0x40))
    func put64(_ v: UInt64, _ o: Int) { var x = v.littleEndian; withUnsafeBytes(of: &x) { sys.replaceSubrange(o..<(o + 8), with: $0) } }
    func put32(_ v: UInt32, _ o: Int) { var x = v.littleEndian; withUnsafeBytes(of: &x) { sys.replaceSubrange(o..<(o + 4), with: $0) } }
    func put16(_ v: UInt16, _ o: Int) { var x = v.littleEndian; withUnsafeBytes(of: &x) { sys.replaceSubrange(o..<(o + 2), with: $0) } }
    put64(0x5000_0000 + UInt64(hashAt), 0x20); put16(UInt16(n), 0x28); put16(UInt16(n), 0x2A)
    put64(0x5000_0000 + UInt64(listAt), 0x30); put16(UInt16(n), 0x38); put16(UInt16(n), 0x3A)
    // Dictionary entries are sorted by hash in real files; keep that order.
    let order = texs.indices.sorted { YTDDocument.joaat(texs[$0].name) < YTDDocument.joaat(texs[$1].name) }
    var blocks: [Data] = []
    for t in order.map({ texs[$0] }) {
        let size = TextureFormatInfo.chainBytes(format: t.format, width: t.w, height: t.h, mips: t.mips) ?? (t.w * t.h)
        var rng = UInt64(YTDDocument.joaat(t.name)) | 1
        var bytes = [UInt8](repeating: 0, count: size)
        if t.splat && (t.format == 0x35545844 || t.format == 0x31545844) {
            bytes = []
            for l in 0..<t.mips { bytes += splatLevel(format: t.format, w: max(4, t.w >> l), h: max(4, t.h >> l), seed: rng &+ UInt64(l)) }
            precondition(bytes.count == size, "splat level sizes")
        } else {
            for i in 0..<size { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; bytes[i] = UInt8(truncatingIfNeeded: rng) }
        }
        blocks.append(Data(bytes))
    }
    let layout = RSC7PageLayout.pack(blocks.map(\.count), alignment: 4096)!
    for (k, t) in order.map({ texs[$0] }).enumerated() {
        let so = structAt + k * 0x90
        sys.replaceSubrange(so..<(so + 0x90), with: tmpl)
        put32(YTDDocument.joaat(t.name), hashAt + k * 4)
        put64(0x5000_0000 + UInt64(so), listAt + k * 8)
        let nameBytes = Array(t.name.utf8) + [0]
        sys.replaceSubrange(namesAt..<(namesAt + nameBytes.count), with: nameBytes)
        put64(0x5000_0000 + UInt64(namesAt), so + 0x28); namesAt += 64
        put16(UInt16(t.w), so + 0x50); put16(UInt16(t.h), so + 0x52); put16(1, so + 0x54)
        let fl = TextureFormatInfo.layout(t.format)
        let stride = fl.map { $0.blockCompressed ? (t.w + 3) / 4 * $0.bytesPerBlock : t.w * $0.bytesPerBlock } ?? t.w
        put16(UInt16(stride), so + 0x56); put32(t.format, so + 0x58); sys[so + 0x5D] = UInt8(t.mips)
        put64(0x6000_0000 + UInt64(layout.offsets[k]), so + 0x70)
    }
    let sysLayout = RSC7PageLayout.pack([sys.count])!
    sys.append(Data(count: sysLayout.totalBytes - sys.count))
    var gfxFlags = layout.flags, gfxSize = layout.totalBytes
    if let pad = padGraphicsTo, let l = RSC7PageLayout.pack([pad]) { gfxFlags = l.flags; gfxSize = l.totalBytes }
    // Page map as in the game's files: root + 8 points at it, counts at bytes 8 and 9.
    put64(0x5000_0000 + UInt64(pageMapAt), 8)
    sys[pageMapAt + 8] = UInt8(RSC7PageLayout.pageCount(sysLayout.flags)); sys[pageMapAt + 9] = UInt8(RSC7PageLayout.pageCount(gfxFlags))
    var gfx = Data(count: gfxSize)
    for (k, b) in blocks.enumerated() { gfx.replaceSubrange(layout.offsets[k]..<(layout.offsets[k] + b.count), with: b) }
    var out = Data("RSC7".utf8)
    for v in [UInt32(13), sysLayout.flags, gfxFlags | 0xD000_0000] { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
    out.append(try YTDDocument.deflateRaw(sys + gfx))
    return out
}
print("== Declared graphics memory: Blood-of-the-Fallen-style fxdecal.ytd")
let bloodTex = [SynthTex(name: "blood_splatter_atlas", w: 4096, h: 2048, format: 0x35545844, mips: 12),
                SynthTex(name: "blood_pool_decal", w: 2048, h: 2048, format: 0x35545844, mips: 12),
                SynthTex(name: "blood_splat_n", w: 2048, h: 2048, format: 0x32495441, mips: 12),
                SynthTex(name: "fx_blood_spray", w: 1024, h: 1024, format: 0x35545844, mips: 1),
                SynthTex(name: "bullet_hole_decal", w: 512, h: 512, format: 0x31545844, mips: 10),
                SynthTex(name: "mystery_fx", w: 512, h: 512, format: 0x3F3F3F3F, mips: 1)]   // not the last block: an unknown-format block extends to the next one
let bloodYTD = try synthYTD(bloodTex)
let bloodURL = file("fxdecal.ytd"); try bloodYTD.write(to: bloodURL)
let bDoc = try YTDDocument.open(url: bloodURL, data: bloodYTD)
check(bDoc.textures.count == 6 && bDoc.repackBlocker() == nil, "synthetic fxdecal.ytd parses (6 textures) and can be repacked")
let declared0 = bDoc.declaredGraphicsBytes
check(declared0 >= GraphicsBudget.estimatedBytes(bDoc), "declared \(GraphicsBudget.mb(declared0)) ≥ estimated texture memory \(GraphicsBudget.mb(GraphicsBudget.estimatedBytes(bDoc)))")
check(try bDoc.repackedWithoutChanges() == nil, "a minimal layout is not 'optimised' by a no-op repack")

// The old bug: reducing pixels in place left the page flags (the game's memory requirement) untouched.
var p1k = TextureReductionPolicy(maxEdge: 1024); p1k.resample = true
let red1k = try bDoc.reduceTextures(policy: p1k)
let r1k = try YTDDocument.open(url: bloodURL, data: red1k.data)
check(r1k.declaredGraphicsBytes < declared0 && red1k.declaredGraphicsAfter == r1k.declaredGraphicsBytes && red1k.declaredGraphicsBefore == declared0,
      "1024 px limit: declared graphics memory \(GraphicsBudget.mb(declared0)) → \(GraphicsBudget.mb(r1k.declaredGraphicsBytes))")
check(r1k.declaredGraphicsBytes * 4 <= declared0, "declared memory dropped by at least 75% (the big decals dominate)")
check(r1k.graphicsSegmentBytes == r1k.declaredGraphicsBytes && r1k.resourceData.count == r1k.systemSize + r1k.declaredGraphicsBytes, "inflated size matches the new page flags")
check((r1k.graphicsFlags & 0xF000_0000) == (bDoc.graphicsFlags & 0xF000_0000) && r1k.systemFlags == bDoc.systemFlags && r1k.version == 13, "version bits and system flags preserved")
for (o, n) in zip(bDoc.textures, r1k.textures) {
    let fmtOK = n.format == o.format
    if max(o.width, o.height) > 1024 && o.format != 0x3F3F3F3F {
        check(max(n.width, n.height) == 1024 && n.width * o.height == n.height * o.width && fmtOK, "\(o.name): \(o.width)×\(o.height) → \(n.width)×\(n.height), aspect ratio and format kept")
        if o.mipLevels > 1 {
            check(n.mipLevels == o.mipLevels - (o.width / n.width).trailingZeroBitCount && n.data == o.data.suffix(n.data.count),
                  "\(o.name): surviving mips byte-identical (alpha preserved exactly), \(n.mipLevels) mips")
        }
    } else {
        check(n.width == o.width && n.height == o.height && n.data.starts(with: o.data) && fmtOK, "\(o.name): within limit or unknown format, kept byte-for-byte")
    }
}
let spray = r1k.textures.first { $0.name == "fx_blood_spray" }!
check(spray.width == 1024 && spray.mipLevels == 1, "single-mip FX texture within limit kept")
var p512 = p1k; p512.maxEdge = 512
let r512 = try YTDDocument.open(url: bloodURL, data: try bDoc.reduceTextures(policy: p512).data)
let spray512 = r512.textures.first { $0.name == "fx_blood_spray" }!
check(spray512.width == 512 && spray512.data.count == 512 * 512 && r512.declaredGraphicsBytes < r1k.declaredGraphicsBytes, "single-mip DXT5 FX texture resampled 1024 → 512, declared memory lower again")
check(r512.predictedDeclaredGraphics(after: r512.planTextureReduction(policy: p512)) == r512.declaredGraphicsBytes, "prediction of an already-fitting file equals its declaration")
check(bDoc.predictedDeclaredGraphics(after: bDoc.planTextureReduction(policy: p512)) == r512.declaredGraphicsBytes, "analyzer prediction equals the rebuilt file's declared memory")
// Single-mip DXT5 alpha survives resampling: a fully transparent block stays transparent.
var preserve = p1k; preserve.preserveNormalMaps = true
let rN = try YTDDocument.open(url: bloodURL, data: try bDoc.reduceTextures(policy: preserve).data)
check(rN.textures.first { $0.name == "blood_splat_n" }!.width == 2048 && rN.declaredGraphicsBytes < declared0, "normal map preserved by setting; others still reduced and declared memory still lower")

// Wasteful original layout (graphics padded to 64 MB): a lossless repack lowers the requirement, pixels untouched.
let padded = try synthYTD(bloodTex, padGraphicsTo: 64 << 20)
let pDoc = try YTDDocument.open(url: bloodURL, data: padded)
if let lossless = try pDoc.repackedWithoutChanges() {
    let l = try YTDDocument.open(url: bloodURL, data: lossless)
    check(l.declaredGraphicsBytes == declared0 && zip(l.textures, pDoc.textures).allSatisfy { $0.0.width == $0.1.width && $0.0.data.starts(with: $0.1.data) },
          "lossless repack: 64 MB → \(GraphicsBudget.mb(l.declaredGraphicsBytes)), every texture identical")
} else { check(false, "lossless repack of a padded layout") }

// Page map (root + 8): its graphics page count must follow the new flags, and may never exceed the original.
check(r1k.pageMapGraphicsCountOffset() != nil, "rebuilt file's page map counts match its page flags")
check(RSC7PageLayout.pageCount(r1k.graphicsFlags) <= RSC7PageLayout.pageCount(bDoc.graphicsFlags), "repacked layout uses no more graphics pages than the original (\(RSC7PageLayout.pageCount(bDoc.graphicsFlags)) → \(RSC7PageLayout.pageCount(r1k.graphicsFlags)))")
for real in [("04_a_sext_stripperinfernus.ytd", "game layout, counts at bytes 8/9"), ("Michael_De_Santa_Character/michael_de_santa.ytd", "tool layout, counts at bytes 0/1")] {
    let u = samples.appendingPathComponent(real.0)
    let d = try YTDDocument.open(url: u, data: Data(contentsOf: u))
    check(d.pageMapGraphicsCountOffset() != nil && d.repackBlocker() == nil, "real \(real.0): page map recognised (\(real.1))")
    var pol = TextureReductionPolicy(maxEdge: 128); pol.resample = true
    let rd = try YTDDocument.open(url: u, data: d.reduceTextures(policy: pol).data)
    check(rd.pageMapGraphicsCountOffset() != nil && rd.declaredGraphicsBytes < d.declaredGraphicsBytes && rd.textures.map(\.name) == d.textures.map(\.name),
          "real \(real.0) reduced to 128 px: declared \(d.declaredGraphicsBytes) → \(rd.declaredGraphicsBytes) bytes, page map still consistent")
}
// No recognisable page map (root zeroed): never repacked.
check(e.repackBlocker() != nil && er2.declaredGraphicsBytes == e.declaredGraphicsBytes, "resource without a recognisable page map: textures reduced, declared memory reported unchanged (not faked)")
// Packer page limit: a block set that wants many pages is refused when only 1 page is allowed.
check(RSC7PageLayout.pack([600_000, 600_000, 600_000], maxPages: 1).map { RSC7PageLayout.pageCount($0.flags) == 1 } ?? true, "page limit respected")
check(RSC7PageLayout.pack(Array(repeating: 1 << 20, count: 200), alignment: 16, maxPages: 2) == nil || RSC7PageLayout.pack(Array(repeating: 1 << 20, count: 200), alignment: 16, maxPages: 2)!.totalBytes >= 200 << 20, "a layout over the page limit is never produced")

print("== Declared graphics memory: OIV and RPF end to end")
let bloodAssembly = bfxAssembly
let botfOIV = file("blood_of_the_fallen.oiv")
do { let w = try ZipArchiveWriter(creating: botfOIV); try w.add(path: "assembly.xml", data: Data(bloodAssembly.utf8)); try w.add(path: "content/fxdecal.ytd", data: bloodYTD); _ = try w.finish() }
// Original resolution, no budget: nothing may claim a memory saving.
var origOpts = UniversalModEngine.Options(); origOpts.policy = TextureReductionPolicy(maxEdge: 16384); origOpts.policy.resample = true; origOpts.policy.convertOpaqueDXT5 = false
let none = try UniversalModEngine.optimize(botfOIV, outputDirectory: tmp.appendingPathComponent("botf-none"), options: origOpts)
check(none.declaredBefore == declared0 && none.declaredAfter == declared0 && none.gpuBytesAfter == none.gpuBytesBefore, "original resolution: declared memory reported unchanged (\(GraphicsBudget.mb(declared0)))")
check(none.outputURL == nil || none.log.contains { $0.contains("NOT reduced") }, "original resolution: user told the game's requirement did not change")
// Blood & decal category limit 1024 px.
var bloodOpts = origOpts; bloodOpts.budget.categoryMaxEdge[.bloodDecal] = 1024
let botf = try UniversalModEngine.optimize(botfOIV, outputDirectory: tmp.appendingPathComponent("botf-1k"), options: bloodOpts)
check(botf.declaredBefore == declared0 && botf.declaredAfter == r1k.declaredGraphicsBytes, "OIV: declared graphics memory \(GraphicsBudget.mb(botf.declaredBefore)) → \(GraphicsBudget.mb(botf.declaredAfter))")
let botfItem = botf.items.first { $0.path.hasSuffix("content/fxdecal.ytd") }
check(botfItem?.declaredBefore == declared0 && botfItem?.declaredAfter == r1k.declaredGraphicsBytes && botfItem?.textures?.count == 6, "per-file declared memory and per-texture rows reported")
check(botfItem?.textures?.filter(\.changed).count == 3 && botfItem?.textures?.first { $0.name == "mystery_fx" }?.changed == false, "3 textures changed, unknown-format texture listed as kept")
check(botfItem?.notes.contains { $0.contains("what the game allocates") } == true, "note says what the game will allocate")
let botfZip = try ZipArchiveReader(url: botf.outputURL!)
let botfOut = try YTDDocument.open(url: bloodURL, data: botfZip.data(botfZip.entry("content/fxdecal.ytd")!))
let botfAsm = try botfZip.data(botfZip.entry("assembly.xml")!)
check(botfOut.declaredGraphicsBytes == r1k.declaredGraphicsBytes && botfAsm == Data(bloodAssembly.utf8), "exported OIV: re-opened YTD declares the lower memory, assembly unchanged")
// Inside an RPF: the game reads the flags from the RPF table of contents, so check them there.
let botfRPF = file("update_blood.rpf")
do { let ed = try RPF7ArchiveEditor(url: fixture); try ed.insert("x64/textures/fxdecal.ytd", from: bloodURL); try ed.rebuild(to: botfRPF); ed.cleanup() }
let rpfRes = try UniversalModEngine.optimize(botfRPF, outputDirectory: tmp.appendingPathComponent("botf-rpf"), options: bloodOpts)
check(rpfRes.declaredBefore == declared0 && rpfRes.declaredAfter == r1k.declaredGraphicsBytes, "RPF: declared memory \(GraphicsBudget.mb(rpfRes.declaredBefore)) → \(GraphicsBudget.mb(rpfRes.declaredAfter))")
if let outRPF = rpfRes.outputURL {
    let rd = try RPF7ArchiveEditor(url: outRPF)
    let node = rd.find("x64/textures/fxdecal.ytd")
    check(node.map { YTDDocument.resourceSizeFromFlags($0.graphicsFlags) } == rpfRes.declaredAfter, "RPF table of contents carries the new graphics flags (what the game reads)")
    let memberURL = file("rpf_member.ytd"); try rd.extract(node!, to: memberURL); rd.cleanup()
    let member = try YTDDocument.open(url: memberURL, data: Data(contentsOf: memberURL))
    check(member.declaredGraphicsBytes == rpfRes.declaredAfter && member.textures.count == 6, "RPF member re-opens with 6 textures and the lower declaration")
    check(RPF7ArchiveValidator.validate(outRPF).isEmpty, "rebuilt RPF validates")
} else { check(false, "RPF output written") }
// A general solution, not a blood-only path: a vehicle dictionary with the same textures and a vehicle limit.
let vehURL = file("adder.ytd"); try bloodYTD.write(to: vehURL)
let vehZip = file("vehicle_mod.zip"); do { let w = try ZipArchiveWriter(creating: vehZip); try w.add(path: "x64/vehicles.rpf/adder.ytd", file: vehURL); _ = try w.finish() }
var vehOpts = origOpts; vehOpts.budget.categoryMaxEdge[.vehicle] = 2048
let veh = try UniversalModEngine.optimize(vehZip, outputDirectory: tmp.appendingPathComponent("veh"), options: vehOpts)
check(veh.declaredAfter < veh.declaredBefore && veh.declaredBefore == declared0, "vehicle mod with a 2048 px limit: declared \(GraphicsBudget.mb(veh.declaredBefore)) → \(GraphicsBudget.mb(veh.declaredAfter))")
// Budget-driven: a per-file budget below the declared size is met on the declared figure too.
var budOpts = origOpts; budOpts.budget.perFileBytes = 8 << 20
let bud = try UniversalModEngine.analyze(botfOIV, options: budOpts)
let budFile = bud.files.first { $0.path.hasSuffix("fxdecal.ytd") }
check(budFile.map { $0.declaredBytes == declared0 && $0.declaredBytesAfter < declared0 && $0.gpuBytesAfter <= 8 << 20 } == true, "analyzer: declared \(GraphicsBudget.mb(declared0)) → \(GraphicsBudget.mb(budFile?.declaredBytesAfter ?? 0)) predicted for an 8 MB budget")

check(budFile?.declaredBytesAfter ?? Int.max <= 8 << 20 && budFile?.fitsAfter == true, "8 MB budget is met on the declared figure, not only on the estimate")
// Budget between the estimate (24 MB) and the declared size (32 MB): the game would still refuse the file, so it must be reduced.
var midOpts = origOpts; midOpts.budget.perFileBytes = 28 << 20
let mid = try UniversalModEngine.optimize(botfOIV, outputDirectory: tmp.appendingPathComponent("botf-mid"), options: midOpts)
check(mid.overBudgetBefore == 1 && mid.overBudgetAfter == 0 && mid.declaredAfter <= 28 << 20 && mid.declaredAfter < declared0,
      "28 MB budget (estimate 24 MB, declared 32 MB): reduced to \(GraphicsBudget.mb(mid.declaredAfter)) declared")


// MARK: Mod functionality preservation — Blood of the Fallen regression (original synthetic assets)
print("== Functionality preservation: Blood-of-the-Fallen-style download")
let decalTex = [SynthTex(name: "blood_splatter_atlas", w: 4096, h: 2048, format: 0x35545844, mips: 12, splat: true),
                SynthTex(name: "blood_pool_decal", w: 2048, h: 2048, format: 0x35545844, mips: 12, splat: true),
                SynthTex(name: "blood_pool_decal_n", w: 2048, h: 2048, format: 0x32495441, mips: 12),
                SynthTex(name: "fx_blood_spray", w: 1024, h: 1024, format: 0x35545844, mips: 1, splat: true),
                SynthTex(name: "blood_drip_cutout", w: 1024, h: 1024, format: 0x31545844, mips: 1, splat: true),
                SynthTex(name: "bullet_hole_decal", w: 512, h: 512, format: 0x31545844, mips: 10, splat: true)]
let fxdecal = try synthYTD(decalTex)
let fxDoc = try YTDDocument.open(url: bloodURL, data: fxdecal)
let spraySt = ModIntegrity.requirement(fxDoc.textures.first { $0.name == "fx_blood_spray" }!).stats[1024]
check(spraySt.map { $0.transparent > 0.3 && $0.transparent < 0.9 && $0.meanRGB[0] > 50 && $0.meanRGB[1] < 5 } == true, "fixture: splat decodes to a red blob on a transparent background (\(Int((spraySt?.transparent ?? 0) * 100))% clear)")
let drip = ModIntegrity.requirement(fxDoc.textures.first { $0.name == "blood_drip_cutout" }!).stats[1024]
check(drip.map { $0.transparent > 0.3 && $0.transparent < 0.9 } == true, "fixture: DXT1 punch-through cutout has real transparency")
var ypt = embFile; ypt[4] = 68
let botfOIVAssembly = """
<?xml version="1.0" encoding="UTF-8"?>
<package version="2.1" id="{B0TF}" target="Five">
  <metadata><name>Blood Test (original fixture)</name><version><major>1</major><minor>0</minor></version><author><displayName>YTD Studio tests</displayName></author></metadata>
  <content>
    <archive path="update\\update.rpf" createIfNotExist="False" type="RPF7">
      <add source="fxdecal.ytd">x64\\textures\\fxdecal.ytd</add>
      <add source="bloodfx.dat">common\\data\\effects\\bloodfx.dat</add>
      <add source="ptfx_blood.ypt">x64\\data\\effects\\ptfx\\ptfx_blood.ypt</add>
    </archive>
  </content>
</package>
"""
let bloodDat = "# id  decal texture         size  life\nBLOOD_POOL  blood_pool_decal  0.8  600\nBLOOD_SPLAT blood_splatter_atlas 0.5 300\nBLOOD_SPRAY fx_blood_spray 0.3 60\nDRIP blood_drip_cutout 0.2 90\n"
let botfMod = file("botf_mod.oiv")
do { let w = try ZipArchiveWriter(creating: botfMod)
     try w.add(path: "assembly.xml", data: Data(botfOIVAssembly.utf8)); try w.add(path: "content/fxdecal.ytd", data: fxdecal)
     try w.add(path: "content/bloodfx.dat", data: Data(bloodDat.utf8)); try w.add(path: "content/ptfx_blood.ypt", data: ypt); _ = try w.finish() }
// A vanilla-style copy in an Uninstall folder: same texture names, smaller. Using it would silently remove the mod.
var vanillaPolicy = TextureReductionPolicy(maxEdge: 256); vanillaPolicy.resample = true
let vanilla = try fxDoc.reduceTextures(policy: vanillaPolicy).data
let botfDownload = file("botf_download.zip")
do { let w = try ZipArchiveWriter(creating: botfDownload)
     try w.add(path: "Blood Test/Blood Test.oiv", file: botfMod); try w.add(path: "Blood Test/Uninstall/fxdecal.ytd", data: vanilla)
     try w.add(path: "Blood Test/readme.txt", data: Data("Install with OpenIV. Uses blood_pool_decal for pools.".utf8)); _ = try w.finish() }

var fnOpts = UniversalModEngine.Options()
fnOpts.budget.perFileBytes = 8 << 20
fnOpts.budget.categoryMaxEdge[.bloodDecal] = 1024
let profile0 = try ModIntegrity.profile(botfDownload, options: fnOpts)
check(profile0.purpose == .blood, "profile: purpose recognised as \(profile0.purpose.rawValue)")
check(profile0.referencedTextureNames.isSuperset(of: ["blood_pool_decal", "blood_splatter_atlas", "fx_blood_spray", "blood_drip_cutout"]), "profile: decal textures referenced by bloodfx.dat recorded (\(profile0.referencedTextureNames.count))")
check(profile0.files["Blood Test/Blood Test.oiv"]?.oivTargets?.count == 3 && profile0.files["Blood Test/Blood Test.oiv/content/ptfx_blood.ypt"]?.textures?.count == 1, "profile: OIV operations and particle dictionary textures recorded")
let fnAnalysis = try UniversalModEngine.analyze(botfDownload, options: fnOpts)
let fnTarget = fnAnalysis.files.first { $0.path == "Blood Test/Blood Test.oiv/content/fxdecal.ytd" }
check(fnTarget?.alternativePath == nil && fnTarget?.details.contains { $0.contains("Uninstall/fxdecal.ytd") && $0.contains("'uninstall' folder") } == true, "uninstall/vanilla copy is refused as a 'lower-resolution' replacement and the reason is shown")
let fn = try UniversalModEngine.optimize(botfDownload, outputDirectory: tmp.appendingPathComponent("botf-fn"), options: fnOpts)
check(fn.outputURL != nil && fn.integrity?.passed == true && fn.integrity?.levelsPassed == [1, 2, 3, 4], "optimised blood mod passes export verification levels 1–4")
if let i = fn.integrity { if !i.passed { for e in i.errors.prefix(10) { print("    L\(e.level) \(e.path): \(e.message)") } } }
let fnDecal = fn.items.first { $0.path == "Blood Test/Blood Test.oiv/content/fxdecal.ytd" }
if verbose { for i in fn.items where i.declaredBefore != nil { print("    item \(i.path): declared \(i.declaredBefore!) → \(i.declaredAfter!) \(i.status.rawValue) \(i.notes.joined(separator: " | ").prefix(300))") } }
check(fn.alternativesUsed == 0 && (fnDecal?.declaredAfter ?? Int.max) <= 8 << 20 && fn.declaredAfter < fn.declaredBefore, "no vanilla substitution; fxdecal.ytd declared \(GraphicsBudget.mb(fnDecal?.declaredBefore ?? 0)) → \(GraphicsBudget.mb(fnDecal?.declaredAfter ?? 0)) (budget 8 MB)")
check((fn.integrity?.texturesChecked ?? 0) >= 7 && (fn.integrity?.referencesChecked ?? 0) >= 4, "verification compared \(fn.integrity?.texturesChecked ?? 0) textures and \(fn.integrity?.referencesChecked ?? 0) data references")
// Reopen the export independently and check what the game needs.
let fnZip = try ZipArchiveReader(url: fn.outputURL!)
let fnOIV = file("fn_out.oiv"); try fnZip.data(fnZip.entry("Blood Test/Blood Test.oiv")!).write(to: fnOIV)
let (fnPkg, fnInner) = try OIVPackage.open(fnOIV)
let fnAsm = try fnInner.data(fnInner.entry("assembly.xml")!)
check(fnPkg.operations.count == 3 && fnPkg.missingSources().isEmpty && fnAsm == Data(botfOIVAssembly.utf8), "exported OIV: 3 install operations, all content present, assembly byte-identical")
let fnDat = try fnInner.data(fnInner.entry("content/bloodfx.dat")!)
check(fnDat == Data(bloodDat.utf8), "blood data file untouched")
let outDecals = try YTDDocument.open(url: bloodURL, data: fnInner.data(fnInner.entry("content/fxdecal.ytd")!))
check(Set(outDecals.textures.map(\.name)) == Set(fxDoc.textures.map(\.name)), "every decal texture name still in fxdecal.ytd")
for t in fxDoc.textures where t.format != 0x32495441 {
    let n = outDecals.textures.first { $0.name == t.name }!
    let a = ModIntegrity.requirement(t), b = ModIntegrity.requirement(n)
    check(ModIntegrity.compareTexture(a, b).isEmpty && n.format == t.format && (b.stats.values.first?.transparent ?? 0) > 0.2,
          "\(t.name): \(t.width)×\(t.height) → \(n.width)×\(n.height), transparency and colour preserved (decoded)")
}
let outYPT = try YTDDocument.open(url: file("p.ypt"), data: fnInner.data(fnInner.entry("content/ptfx_blood.ypt")!), allowEmbedded: true)
check(outYPT.version == 68 && outYPT.textures.map(\.name) == ["michael_de_santa"], "particle dictionary still opens with its texture")
check(fn.log.contains { $0.contains("Level 5 (in-game) not verified") }, "report says in-game behaviour is not verified")

// Aggressive: 512 px forces the single-mip DXT5 spray and the DXT1 punch-through cutout through the block resampler.
var aggOpts = fnOpts; aggOpts.budget.categoryMaxEdge[.bloodDecal] = 512
let agg = try UniversalModEngine.optimize(botfDownload, outputDirectory: tmp.appendingPathComponent("botf-512"), options: aggOpts)
check(agg.integrity?.passed == true && agg.repairAttempts == 0, "512 px: resampled single-mip decals pass decoded transparency/colour checks without repair")
if let out = agg.outputURL {
    let z = try ZipArchiveReader(url: out); let u = file("agg.oiv"); try z.data(z.entry("Blood Test/Blood Test.oiv")!).write(to: u)
    let (_, iz) = try OIVPackage.open(u)
    let d = try YTDDocument.open(url: bloodURL, data: iz.data(iz.entry("content/fxdecal.ytd")!))
    for name in ["fx_blood_spray", "blood_drip_cutout"] {
        let o = ModIntegrity.requirement(fxDoc.textures.first { $0.name == name }!).stats[1024]!
        let n = ModIntegrity.requirement(d.textures.first { $0.name == name }!)
        let ns = n.stats[512]!
        check(n.width == 512 && abs(o.transparent - ns.transparent) < 0.05 && abs(o.meanRGB[0] - ns.meanRGB[0]) < 12,
              String(format: "\(name) resampled 1024 → 512: clear area %.0f%% → %.0f%%, red %.0f → %.0f", o.transparent * 100, ns.transparent * 100, o.meanRGB[0], ns.meanRGB[0]))
    }
} else { check(false, "512 px export written") }

print("== Functionality preservation: broken exports are detected")
func doctor(_ ytd: Data, _ change: (inout Data, YTDTexture) -> Void, only name: String) throws -> Data {
    let d = try YTDDocument.open(url: bloodURL, data: ytd)
    var res = d.resourceData
    let t = d.textures.first { $0.name == name }!
    change(&res, t)
    var f = Data(ytd.prefix(16)); f.append(try YTDDocument.deflateRaw(res)); return f
}
func profileOf(_ ytd: Data, dat: String = bloodDat) throws -> ModFunctionalityProfile {
    let u = file("doctored-\(UUID().uuidString).oiv"); let w = try ZipArchiveWriter(creating: u)
    try w.add(path: "assembly.xml", data: Data(botfOIVAssembly.utf8)); try w.add(path: "content/fxdecal.ytd", data: ytd)
    try w.add(path: "content/bloodfx.dat", data: Data(dat.utf8)); try w.add(path: "content/ptfx_blood.ypt", data: ypt); _ = try w.finish()
    return try ModIntegrity.profile(u, options: fnOpts, singleFileName: "botf_mod.oiv")
}
let base = try profileOf(fxdecal)
let goodOut = try fnInner.data(fnInner.entry("content/fxdecal.ytd")!)
check(ModIntegrity.verify(original: base, exported: try profileOf(goodOut), budget: fnOpts.budget).passed, "the real optimised fxdecal.ytd verifies against the original")
// 1. Decal alpha wiped (every alpha endpoint 0): the decal would be invisible -> no blood.
let invisible = try doctor(goodOut, { res, t in var o = t.graphicsDataOffset; while o + 16 <= t.graphicsDataOffset + t.data.count { res[o] = 0; res[o + 1] = 0; o += 16 } }, only: "blood_pool_decal")
let r1 = ModIntegrity.verify(original: base, exported: try profileOf(invisible), budget: fnOpts.budget)
check(!r1.passed && r1.errors.contains { $0.message.contains("blood_pool_decal") && ($0.message.contains("transparent") || $0.message.contains("transparency")) }, "invisible decal (alpha wiped) is detected")
// 2. A renamed texture: the data file's reference would no longer resolve.
let renamed = try doctor(goodOut, { res, t in let o = Int(res.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: t.metadataOffset + 0x28, as: UInt64.self) } & 0x0FFF_FFFF); res[o] = UInt8(ascii: "x") }, only: "fx_blood_spray")
let renamedProfile = try profileOf(renamed)
check(!ModIntegrity.verify(original: base, exported: renamedProfile, budget: fnOpts.budget).passed, "renamed / unparsable texture dictionary is detected")
// 3. Colour destroyed (endpoints set to white).
let bleached = try doctor(goodOut, { res, t in var o = t.graphicsDataOffset; while o + 16 <= t.graphicsDataOffset + t.data.count { for k in 8..<12 { res[o + k] = 0xFF }; o += 16 } }, only: "blood_splatter_atlas")
check(ModIntegrity.verify(original: base, exported: try profileOf(bleached), budget: fnOpts.budget).errors.contains { $0.message.contains("colour changed") }, "colour damage (blood turned white) is detected")
// 4. A data file changed / removed.
let r4 = ModIntegrity.verify(original: base, exported: try profileOf(goodOut, dat: "changed"), budget: fnOpts.budget)
check(r4.errors.contains { $0.path.hasSuffix("bloodfx.dat") && $0.message.contains("only textures may be changed") }, "changed data file is detected")
// 5. A mip chain removed from a decal.
let o5 = base.files.values.flatMap { $0.textures ?? [] }.first { $0.name == "blood_pool_decal" }!
let n5 = TextureRequirement(name: o5.name, format: o5.format, width: 1024, height: 1024, mips: 1, stats: [:])
check(ModIntegrity.compareTexture(o5, n5).contains { $0.contains("mip chain removed") }, "removed mip chain is detected")

print("== Functionality preservation: automatic repair")
var faultOpts = fnOpts
let injected = AtomicFlag()
faultOpts.faultInjection = { path, url in
    guard path.hasSuffix("content/fxdecal.ytd"), injected.setOnce(), let d = try? Data(contentsOf: url),
          let bad = try? doctor(d, { res, t in var o = t.graphicsDataOffset; while o + 16 <= t.graphicsDataOffset + t.data.count { res[o] = 0; res[o + 1] = 0; o += 16 } }, only: "blood_pool_decal") else { return }
    try? bad.write(to: url)
}
let repaired = try UniversalModEngine.optimize(botfDownload, outputDirectory: tmp.appendingPathComponent("botf-repair"), options: faultOpts)

check(repaired.repairAttempts == 1 && repaired.integrity?.passed == true, "broken decal detected after export, original restored, mod rebuilt and re-verified")
check(repaired.items.contains { $0.path.hasSuffix("content/fxdecal.ytd") && $0.status == .restored } && repaired.log.contains { $0.contains("Repair: original restored") }, "the repaired file is reported as 'original restored'")
if let out = repaired.outputURL {
    let z = try ZipArchiveReader(url: out); let u = file("rep.oiv"); try z.data(z.entry("Blood Test/Blood Test.oiv")!).write(to: u)
    let (_, iz) = try OIVPackage.open(u)
    let repYTD = try iz.data(iz.entry("content/fxdecal.ytd")!)
    check(repYTD == fxdecal, "exported fxdecal.ytd is the untouched original (never the broken one)")
} else { check(false, "repaired export written") }
// Unrepairable: every attempt breaks -> nothing exported.
var alwaysBad = fnOpts
alwaysBad.faultInjection = { path, url in
    guard path.hasSuffix("content/fxdecal.ytd"), let d = try? Data(contentsOf: url),
          let bad = try? doctor(d, { res, t in var o = t.graphicsDataOffset; while o + 16 <= t.graphicsDataOffset + t.data.count { res[o] = 0; res[o + 1] = 0; o += 16 } }, only: "blood_pool_decal") else { return }
    try? bad.write(to: url)
}
var noRepair = alwaysBad; noRepair.verifyExport = true
let rrBad = try UniversalModEngine.optimize(botfDownload, outputDirectory: tmp.appendingPathComponent("botf-norepair"), options: noRepair)
check(rrBad.integrity?.passed == true && rrBad.repairAttempts >= 1, "a file that keeps failing is restored to its original rather than exported broken")

print("== Functionality preservation: previously working blood mod (loose files, full mip chains)")
let bgTex = [SynthTex(name: "blood_splat_a", w: 1024, h: 1024, format: 0x35545844, mips: 11, splat: true),
             SynthTex(name: "blood_splat_b", w: 512, h: 512, format: 0x31545844, mips: 10, splat: true)]
let bgZip = file("blood_and_gore_like.zip")
do { let w = try ZipArchiveWriter(creating: bgZip); try w.add(path: "update/x64/textures/fxdecal.ytd", data: try synthYTD(bgTex))
     try w.add(path: "update/common/data/effects/decals.dat", data: Data("blood_splat_a 1\nblood_splat_b 2\n".utf8)); _ = try w.finish() }
var bgOpts = UniversalModEngine.Options(); bgOpts.budget.categoryMaxEdge[.bloodDecal] = 512
let bg = try UniversalModEngine.optimize(bgZip, outputDirectory: tmp.appendingPathComponent("bg"), options: bgOpts)
check(bg.outputURL != nil && bg.integrity?.passed == true && bg.texturesReduced == 1 && bg.declaredAfter < bg.declaredBefore, "Blood-&-Gore-style mod still optimises and verifies (1 texture reduced, declared memory lower)")


// MARK: Mod intelligence — dependency graph, Blood FX validation, conflicts, repair center
print("== Mod intelligence: identifiers, dependency graph, Blood FX validation")
check(ModIntelligence.identifiers(in: Data("\u{0}\u{1}blood_pool_decal\u{0}ab\u{0}9xyz\u{0}Fx_Blood_Spray.dds\u{2}".utf8)) == ["blood_pool_decal", "fx_blood_spray.dds"],
      "identifiers: printable names ≥ 4 chars starting with a letter, lowercased; no structure is parsed")
let intel = try ModIntelligence.analyze([botfDownload], options: fnOpts)
let datEdges = Set(intel.edges.filter { $0.kind == .dataTexture && $0.from.hasSuffix("content/bloodfx.dat") && $0.to.hasSuffix("content/fxdecal.ytd") }.map(\.name))
check(datEdges == ["blood_pool_decal", "blood_splatter_atlas", "fx_blood_spray", "blood_drip_cutout"], "graph: bloodfx.dat → fxdecal.ytd edges for every decal it names (\(datEdges.sorted()))")
check(intel.edges.contains { $0.kind == .installs && $0.to.hasSuffix("x64\\textures\\fxdecal.ytd") }, "graph: OIV install targets recorded")
check(intel.categories[.bloodGore, default: 0] > 0 && intel.categories[.particle, default: 0] > 0, "categories: blood & particle detected")
func fx(_ r: ModIntelligenceReport, _ n: String) -> BloodFXCheck.Status? { r.bloodFX.first { $0.name == n }?.status }
check(fx(intel, "Blood / decal textures present") == .pass && fx(intel, "Data references resolve") == .pass && fx(intel, "Required files open and are included") == .pass,
      "Blood FX: textures present, data references resolve, every required file opens")
check(fx(intel, "Decal transparency") == .pass, "Blood FX: decal transparency passes on the original (\(intel.bloodFX.first { $0.name == "Decal transparency" }?.detail ?? ""))")
check(fx(intel, "Graphics memory") == .fail && intel.diagnostics.contains { $0.code == "over-budget" && $0.asset.hasSuffix("content/fxdecal.ytd") && $0.repair == .fitToBudget },
      "Blood FX: the 32 MB fxdecal.ytd is reported over the 8 MB budget, with an automatic repair")
check(!intel.bloodFXPassed, "Blood FX: overall NOT passed while a dictionary is over budget (no fake success)")
check(intel.diagnostics.contains { $0.code == "texture-name-clash" }, "diagnostics: Uninstall copy with the same texture names flagged as a load-order clash")
check(fx(intel, "Verified in game") == .notApplicable, "Blood FX: in-game verification is never claimed")
check(intel.diagnostics.allSatisfy { !$0.what.isEmpty && !$0.why.isEmpty }, "every diagnostic says what is wrong and why it matters")

print("== Mod intelligence: repair center (verified, separate output)")
let botfSHA = try StudioHash.sha256Hex(of: botfDownload)
let fixed = try ModIntelligence.repair(botfDownload, action: .fitToBudget, outputDirectory: tmp.appendingPathComponent("intel-fit"), base: fnOpts)
check(fixed.outputURL != nil && fixed.integrity?.passed == true, "repair fit-to-budget: output written and verified against the original")
if let out = fixed.outputURL {
    let after = try ModIntelligence.analyze([out], options: fnOpts)
    check(fx(after, "Graphics memory") == .pass && fx(after, "Decal transparency") == .pass && fx(after, "Data references resolve") == .pass,
          "repair fit-to-budget: Blood FX re-run on the EXPORT passes memory, transparency and references")
    let afterEdges = Set(after.edges.filter { $0.kind == .dataTexture && $0.from.hasSuffix("content/bloodfx.dat") }.map(\.name))
    check(afterEdges == datEdges, "repair fit-to-budget: every decal reference still resolves after optimisation")
}
check(try StudioHash.sha256Hex(of: botfDownload) == botfSHA, "repair: the imported original is byte-identical afterwards")
let paddedURL = file("padded_fxdecal.ytd"); try padded.write(to: paddedURL)
let paddedIntel = try ModIntelligence.analyze([paddedURL], options: UniversalModEngine.Options())
check(paddedIntel.diagnostics.contains { $0.code == "declared-oversized" && $0.repair == .losslessRepack }, "diagnostics: 64 MB declared for far less texture data → lossless repack offered")
let repacked = try ModIntelligence.repair(paddedURL, action: .losslessRepack, outputDirectory: tmp.appendingPathComponent("intel-repack"), base: UniversalModEngine.Options())
if let out = repacked.outputURL {
    let a = try YTDDocument.open(url: out, data: Data(contentsOf: out)), b = try YTDDocument.open(url: paddedURL, data: padded)
    check(a.declaredGraphicsBytes < b.declaredGraphicsBytes && zip(a.textures, b.textures).allSatisfy { $0.data == $1.data && $0.width == $1.width && $0.format == $1.format },
          "repair lossless repack: declared \(b.declaredGraphicsBytes >> 20) MB → \(a.declaredGraphicsBytes >> 20) MB with every texture byte-identical")
} else { check(false, "repair lossless repack produced an output: \(repacked.log.suffix(3))") }

print("== Mod intelligence: conflicts between blood mods")
let both = try ModIntelligence.analyze([botfDownload, bgZip], names: ["Blood Test", "Blood & Gore-like"], options: fnOpts)
check(both.conflicts.contains { $0.gameFile == "fxdecal.ytd" && $0.bloodChain }, "conflict: both mods replace fxdecal.ytd with different contents (blood chain)")
check(both.diagnostics.contains { $0.code == "mixed-blood-chain" }, "conflict: partial overlap of blood files across mods reported")
check(fx(both, "No conflicting blood mods") == .warning, "Blood FX: conflicting blood mods → warning")
check(!ModIntelligence.markdown(both).isEmpty && ModIntelligence.markdown(both).contains("Nothing was tested in the game"), "report: markdown states that nothing was tested in game")

print("== Mod intelligence: broken decal detection")
// The good fixture with the pool decal's DXT5 alpha forced to 255 (what a broken export that drops alpha looks like).
let opaqueDecal = try doctor(fxdecal, { res, t in var o = t.graphicsDataOffset; while o + 16 <= t.graphicsDataOffset + t.data.count { res[o] = 255; res[o + 1] = 255; for k in 2..<8 { res[o + k] = 0 }; o += 16 } }, only: "blood_pool_decal")
let opaqueURL = file("x64/textures/fxdecal_opaque.ytd")
try FileManager.default.createDirectory(at: opaqueURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try opaqueDecal.write(to: opaqueURL)
let opaqueIntel = try ModIntelligence.analyze([opaqueURL], options: UniversalModEngine.Options())
check(fx(opaqueIntel, "Decal transparency") == .warning, "Blood FX: decals that lost their transparency are flagged (\(opaqueIntel.bloodFX.first { $0.name == "Decal transparency" }?.detail ?? ""))")
check(opaqueIntel.diagnostics.contains { $0.code == "decal-opaque" && $0.what.contains("blood_pool_decal") }, "diagnostics: the decal that lost its alpha is named")
check(opaqueIntel.diagnostics.contains { $0.code == "decal-no-mips" && $0.what.contains("fx_blood_spray") }, "diagnostics: 1024 px decal without mipmaps reported (information)")

print("== Relative texture scale (50 % / 25 %)")
let scaleDoc = try YTDDocument.open(url: bloodURL, data: synthYTD([SynthTex(name: "a", w: 1024, h: 1024, format: 0x35545844, mips: 11),
                                                                     SynthTex(name: "b", w: 256, h: 128, format: 0x31545844, mips: 9)]))
for (steps, a, b) in [(1, 512, 128), (2, 256, 64)] {
    var pol = TextureReductionPolicy(maxEdge: 16384); pol.scaleSteps = steps; pol.minEdge = 16
    let plan = scaleDoc.planTextureReduction(policy: pol)
    let dims = plan.map { (t, d) -> Int in if case .reduce(let p) = d { return max(p.newWidth, p.newHeight) }; return max(t.width, t.height) }
    check(dims.sorted() == [b, a], "scale \(100 >> steps) %: every texture scaled relative to its own size → \(dims)")
}
var pol0 = TextureReductionPolicy(maxEdge: 16384); pol0.scaleSteps = 0
check(scaleDoc.planTextureReduction(policy: pol0).allSatisfy { if case .keep = $0.1 { return true }; return false }, "scale 100 %: nothing reduced")

print("== Live progress: items reported while the mod is processed")
final class ItemLog: @unchecked Sendable { var items: [UniversalModEngine.ItemResult] = [] }
let liveLog = ItemLog()
var liveOpts = bgOpts; liveOpts.onItem = { liveLog.items.append($0) }
let liveRes = try UniversalModEngine.optimize(bgZip, outputDirectory: tmp.appendingPathComponent("live"), options: liveOpts)
let liveLeaf = liveLog.items.filter { $0.category != .package && $0.category != .archive }
check(liveLeaf.count >= 2 && liveLeaf.reduce(Int64(0)) { $0 + $1.bytesBefore } > 0, "live progress: \(liveLeaf.count) measured item(s) with real byte sizes (not 0 KB → 0 KB)")
check(liveLeaf.contains { $0.path.hasSuffix("fxdecal.ytd") && ($0.declaredAfter ?? Int.max) < ($0.declaredBefore ?? 0) } && liveRes.outputURL != nil, "live progress: the decal dictionary's declared memory drop is reported per item")


// MARK: Storage management (temporary processing, cleanup, policy)
print("== Storage manager: scan, policy, cleanup")
let sroot = file("storage-test")
let roots = StudioStorage.Roots(projects: sroot.appendingPathComponent("Projects"), inbox: sroot.appendingPathComponent("Inbox"),
                                exports: sroot.appendingPathComponent("Exports"), temporary: sroot.appendingPathComponent("tmp"))
let fmS = FileManager.default
let projID = UUID()
let projDir = roots.projects.appendingPathComponent(projID.uuidString)
try fmS.createDirectory(at: projDir.appendingPathComponent("original/Blood Test"), withIntermediateDirectories: true)
try fmS.createDirectory(at: projDir.appendingPathComponent("optimized"), withIntermediateDirectories: true)
try Data(repeating: 7, count: 300_000).write(to: projDir.appendingPathComponent("original/Blood Test/mod.oiv"))
try Data(repeating: 8, count: 100_000).write(to: projDir.appendingPathComponent("optimized/mod_optimized.oiv"))
try Data(#"{"name":"Blood Test"}"#.utf8).write(to: projDir.appendingPathComponent("project.json"))
let inboxDir = roots.inbox.appendingPathComponent(UUID().uuidString); try fmS.createDirectory(at: inboxDir, withIntermediateDirectories: true)
let stagedFile = inboxDir.appendingPathComponent("fxdecal.ytd"); try Data(repeating: 1, count: 50_000).write(to: stagedFile)
let exportDir = try StudioStorage.makeExportDirectory(roots)
let exportFile = exportDir.appendingPathComponent("fxdecal_optimized.ytd"); try Data(repeating: 2, count: 20_000).write(to: exportFile)
let oldScratch = roots.temporary.appendingPathComponent("ModOptimize-OLD"); try fmS.createDirectory(at: oldScratch, withIntermediateDirectories: true)
try Data(repeating: 3, count: 40_000).write(to: oldScratch.appendingPathComponent("x.bin"))
try fmS.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: oldScratch.appendingPathComponent("x.bin").path)
try fmS.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: oldScratch.path)
let freshScratch = roots.temporary.appendingPathComponent("ModProfile-NEW"); try fmS.createDirectory(at: freshScratch, withIntermediateDirectories: true)
try Data(repeating: 4, count: 10_000).write(to: freshScratch.appendingPathComponent("y.bin"))
let activeScratch = roots.temporary.appendingPathComponent("ModAnalysis-ACTIVE"); try fmS.createDirectory(at: activeScratch, withIntermediateDirectories: true)
try Data(repeating: 5, count: 10_000).write(to: activeScratch.appendingPathComponent("z.bin"))
try fmS.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: activeScratch.appendingPathComponent("z.bin").path)
try fmS.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: activeScratch.path)
ActiveWorkRegistry.shared.add(activeScratch)

let sscan = StudioStorage.scan(roots)
check(sscan.items(.importedMod).count == 1 && sscan.items(.importedMod)[0].name == "Blood Test" && sscan.bytes(.importedMod) >= 300_000, "storage scan: imported mod listed with its name and measured size")
check(sscan.items(.export).count == 2 && sscan.items(.staged).count == 1, "storage scan: project output + finished export listed as awaiting action; staged file listed")

check(sscan.items(.temporary).count == 3 && sscan.items(.temporary).first { $0.name == "ModAnalysis-ACTIVE" }?.inUse == true
      && sscan.items(.temporary).filter { $0.inUse }.count == 1, "storage scan: scratch folders listed; a running job's folder shown as In use (protected, not hidden)")
check(sscan.totalBytes >= 300_000 + 100_000 + 50_000 + 20_000 + 40_000 && sscan.availableBytes != nil, "storage scan: total and free space reported")
let cleaned = StudioStorage.deleteTemporary(roots, minimumAge: 120)
check(cleaned.count == 1 && !fmS.fileExists(atPath: oldScratch.path) && fmS.fileExists(atPath: freshScratch.path) && fmS.fileExists(atPath: activeScratch.path),
      "delete temporary: only the stale scratch folder removed; a fresh one and a running job's folder kept")
let launch = StudioStorage.cleanAbandoned(roots, minimumAge: 0)
check(launch.count >= 1 && !fmS.fileExists(atPath: freshScratch.path) && fmS.fileExists(atPath: activeScratch.path), "launch cleanup: abandoned scratch removed, active job untouched")
check(fmS.fileExists(atPath: exportFile.path) && fmS.fileExists(atPath: projDir.appendingPathComponent("optimized/mod_optimized.oiv").path) && fmS.fileExists(atPath: stagedFile.path),
      "cleanup never touches exports, project outputs or fresh staged files")
expectThrows("refuses to delete outside the app's storage") {
    try StudioStorage.delete(StorageItem(kind: .other, name: "user file", url: botfDownload, bytes: 1, fileCount: 1, modified: Date()), roots: roots)
}
check(fmS.fileExists(atPath: botfDownload.path), "a file outside the storage roots survives a delete request")
// Policies.
check(StudioStorage.release(importedCopy: projDir.appendingPathComponent("original"), policy: .keepImports, roots: roots) == 0 && fmS.fileExists(atPath: projDir.appendingPathComponent("original").path), "policy keep imports: imported copy kept")
check(StudioStorage.release(importedCopy: projDir.appendingPathComponent("original"), policy: .askEachTime, keepAnswer: nil, roots: roots) == 0, "policy ask, not answered: nothing deleted")
check(StudioStorage.release(importedCopy: projDir.appendingPathComponent("original"), policy: .temporaryOnly, roots: roots) >= 300_000 && !fmS.fileExists(atPath: projDir.appendingPathComponent("original").path), "policy temporary only: imported copy deleted when the screen closes")
check(StudioStorage.release(importedCopy: stagedFile, policy: .keepExportsOnly, roots: roots) > 0 && !fmS.fileExists(atPath: inboxDir.path), "staged single file: its whole Inbox folder removed")
check(!StudioStorage.exportSaved(exportFile, policy: .keepExportsOnly, roots: roots) && fmS.fileExists(atPath: exportFile.path), "policy keep exports: saved export kept")
check(StudioStorage.exportSaved(exportFile, policy: .temporaryOnly, roots: roots) && !fmS.fileExists(atPath: exportDir.path), "policy temporary only: export deleted only after it was saved")
check(StoragePolicy.current(UserDefaults(suiteName: "ytd-test-\(UUID().uuidString)")!) == .temporaryOnly, "default storage policy is temporary processing only")
ActiveWorkRegistry.shared.remove(activeScratch)

// MARK: Device profile and presets
print("== Device detection and presets")
let dev = DeviceProfile.current()
check(!dev.identifier.isEmpty && dev.physicalMemory > 0 && dev.processorCount > 0, "device: identifier '\(dev.identifier)', \(String(format: "%.1f", dev.ramGB)) GB RAM read from the system")
check(DeviceProfile.machineIdentifier(environment: ["SIMULATOR_MODEL_IDENTIFIER": "iPhone18,4"]) == "iPhone18,4", "device: simulator identifier honoured")
check(DeviceProfile.names["iPhone18,4"] == "iPhone Air" && DeviceProfile.family("iPhone18,4") == "iPhone" && DeviceProfile.names["iPhone99,9"] == nil, "device: identifier → name table; unknown models stay unnamed")
func fakeDevice(_ gb: Double, avail: UInt64? = nil) -> DeviceProfile {
    var d = dev; d.identifier = "iPhone99,9"; d.marketingName = nil; d.physicalMemory = UInt64(gb * 1_073_741_824); d.availableProcessMemory = avail; d.lowPowerMode = false; d.thermalState = "nominal"; return d
}
let air = fakeDevice(12), small = fakeDevice(3), squeezed = fakeDevice(12, avail: 1 << 30)
check(air.baseBudgetBytes == 256 << 20 && small.baseBudgetBytes == 64 << 20, "presets: budget follows measured RAM (12 GB → 256 MB, 3 GB → 64 MB)")
check(squeezed.baseBudgetBytes < air.baseBudgetBytes, "presets: less free process memory lowers the budget (total RAM is not available memory)")
check(air.recommended == .balanced && small.recommended == .lowMemory, "presets: recommendation follows the device")
let ps = air.presets()
check(ps.count == 6 && zip(ps, ps.dropFirst()).allSatisfy { ($0.budgetBytes ?? 0) >= ($1.budgetBytes ?? 0) && $0.example.after >= $1.example.after }, "presets: Ultra → Extreme strictly lower memory targets")
check(ps.allSatisfy { $0.summary.contains("Texture target") && $0.summary.contains("Mipmaps") && $0.summary.contains("Formats") && $0.summary.contains("Quality") }, "presets: each explains target, mip policy, format policy and trade-offs")
let extreme = ps.last!
check(extreme.example.edge == 512 && extreme.example.after < extreme.example.before / 50, "preset Extreme: 4096² DXT5 → 512² (exact arithmetic)")
// A preset's settings change real output.
var presetOpts = UniversalModEngine.Options(); presetOpts.policy = TextureReductionPolicy(maxEdge: extreme.maxEdge); presetOpts.policy.scalePercent = extreme.scalePercent; presetOpts.policy.resample = true
presetOpts.budget.perFileBytes = extreme.budgetBytes
let presetRun = try UniversalModEngine.optimize(bgZip, outputDirectory: tmp.appendingPathComponent("preset"), options: presetOpts)
check(presetRun.outputURL != nil && presetRun.integrity?.passed == true && presetRun.gpuBytesAfter < presetRun.gpuBytesBefore / 4, "preset Extreme applied to a mod: verified export, texture memory \(presetRun.gpuBytesBefore >> 10) → \(presetRun.gpuBytesAfter >> 10) KB")

// MARK: Controls: continuous percent, role limits, per-file and per-texture overrides
print("== Advanced controls reach the engine")
let roleDoc = try YTDDocument.open(url: bloodURL, data: synthYTD([SynthTex(name: "body_d", w: 2048, h: 2048, format: 0x35545844, mips: 12),
                                                                    SynthTex(name: "body_n", w: 2048, h: 2048, format: 0x32495441, mips: 12),
                                                                    SynthTex(name: "body_s", w: 2048, h: 2048, format: 0x31545844, mips: 12)]))
func edges(_ pol: TextureReductionPolicy) -> [String: Int] {
    Dictionary(uniqueKeysWithValues: roleDoc.planTextureReduction(policy: pol).map { (t, d) -> (String, Int) in
        if case .reduce(let p) = d { return (t.name, max(p.newWidth, p.newHeight)) }; return (t.name, max(t.width, t.height)) })
}
var rp = TextureReductionPolicy(maxEdge: 16384); rp.normalMaxEdge = 512; rp.specularMaxEdge = 256; rp.diffuseMaxEdge = 1024
check(edges(rp) == ["body_d": 1024, "body_n": 512, "body_s": 256], "role limits: diffuse 1024, normal 512, specular 256 (\(edges(rp)))")
var pp = TextureReductionPolicy(maxEdge: 16384); pp.scalePercent = 70
check(edges(pp).values.allSatisfy { $0 == 1024 }, "percent 70 %: 2048 lands on 1024 (largest halving step ≤ 1434)")
pp.scalePercent = 30
check(edges(pp).values.allSatisfy { $0 == 512 }, "percent 30 %: 2048 lands on 512")
var op = rp; op.nameCaps = ["body_n": 0, "body_d": 256]
check(edges(op) == ["body_d": 256, "body_n": 2048, "body_s": 256], "per-texture overrides win: body_n kept, body_d 256")
var ovOpts = UniversalModEngine.Options(); ovOpts.policy = TextureReductionPolicy(maxEdge: 256); ovOpts.policy.resample = true
ovOpts.budget.perFileBytes = 1 << 20
ovOpts.fileMaxEdge = ["update/x64/textures/fxdecal.ytd": 0]
let ovRun = try UniversalModEngine.optimize(bgZip, outputDirectory: tmp.appendingPathComponent("override-keep"), options: ovOpts)
check(ovRun.texturesReduced == 0 && ovRun.outputURL == nil, "per-file override 'keep unchanged' beats the size limit and the budget (nothing exported because nothing changed)")
ovOpts.fileMaxEdge = [:]; ovOpts.textureOverrides = ["update/x64/textures/fxdecal.ytd": ["blood_splat_a": 0]]
let ovRun2 = try UniversalModEngine.optimize(bgZip, outputDirectory: tmp.appendingPathComponent("override-tex"), options: ovOpts)
let ovTex = ovRun2.items.first { $0.path.hasSuffix("fxdecal.ytd") }?.textures ?? []
check(ovTex.first { $0.name == "blood_splat_a" }.map { $0.widthAfter == $0.widthBefore } == true && ovTex.first { $0.name == "blood_splat_b" }.map { $0.widthAfter < $0.widthBefore } == true,
      "per-texture override: blood_splat_a kept, blood_splat_b reduced, in the written file")
let planReport = try UniversalModEngine.analyze(bgZip, options: ovOpts)
let planRows = planReport.files.first { $0.path.hasSuffix("fxdecal.ytd") }?.texturePlan ?? []
check(planRows.count == 2 && planRows.contains { $0.name == "blood_splat_a" && !$0.keptBecause.isEmpty } && planRows.contains { $0.name == "blood_splat_b" && $0.newWidth < $0.width && $0.newBytes < $0.bytes },
      "preview rows: per-texture before/after sizes and the reason a texture is kept")
check(TextureUseCategory.classify("x64/data/effects/ptfx/ptfx_fire.ypt") == .effects && TextureUseCategory.classify("x64/textures/fxdecal.ytd") == .bloodDecal, "categories: effects textures have their own limit")

// MARK: Processing stages
print("== Processing stages are reported in order")
final class StageLog: @unchecked Sendable { var stages: [ProcessingStage] = [] }
let stageLog = StageLog()
var stOpts = bgOpts; stOpts.onStage = { stageLog.stages.append($0) }
_ = try UniversalModEngine.optimize(bgZip, outputDirectory: tmp.appendingPathComponent("stages"), options: stOpts)
let distinct = stageLog.stages.reduce(into: [ProcessingStage]()) { if $0.last != $1 { $0.append($1) } }
check(Set(distinct).isSuperset(of: [.inspecting, .readingArchives, .calculatingMemory, .optimizing, .rebuilding, .exporting, .validating, .cleaning]) && distinct.last == .cleaning,
      "stages: \(distinct.map(\.rawValue)) — real stages, cleaning last")

// MARK: Format detection by signature
print("== Format detection by signature (not extension)")
func detect(_ name: String, _ bytes: [UInt8]) throws -> AssetDetectionResult { let u = file(name); try Data(bytes + [UInt8](repeating: 0, count: 32)).write(to: u); return try AssetFormatRegistry.inspect(url: u) }
check(try detect("a.wtd", [0x52, 0x53, 0x43, 0x05]).displayName.contains("RSC5") , "GTA IV RSC5 resource recognised by signature")
check(try detect("strings.gxt2", Array("2TXG".utf8)).displayName.contains("GXT2"), "GXT2 text table recognised")
check(try detect("sfx.awc", Array("ADAT".utf8)).displayName.contains("AWC"), "AWC audio container recognised")
check(try detect("renamed.ytd", Array("RPF7".utf8)).confidence == .signatureMismatch, "RPF7 inside a .ytd name: reported as a mismatch, not trusted by extension")
check(try detect("gta4.rpf", Array("RPF3".utf8)).explanation.contains("Not readable"), "GTA IV RPF3: recognised and honestly reported as not readable")

// MARK: GTA V iOS port rules (facts from the port's MIT source; not run on the port)
print("== GTA V iOS port compatibility")
check(try { let w = file("writer.rpf"); try RPF7ArchiveWriter.write(files: [RPF7WriteFile(path: "a.txt", sourceURL: modJSON)], to: w); return try Data(contentsOf: w).prefix(4) == Data("7FPR".utf8) && RPF7ArchiveReader(url: w).entries.map(\.path) == ["a.txt"] }(),
      "new archives are written with GTA V's own 7FPR header and read back")
check(IOSPortRules.gamePath("Altima/x64e.rpf/levels/gta5/vehicles.rpf/oracle.yft") == "x64/levels/gta5/vehicles.rpf/oracle.yft"
      && IOSPortRules.gamePath("update/x64/dlcpacks/a80/dlc.rpf") == "x64/dlcPacks/a80/dlc.rpf"
      && IOSPortRules.gamePath("update/update.rpf/common/data/handling.meta") == "common/data/handling.meta"
      && IOSPortRules.gamePath("readme.txt") == nil, "port path translation: OpenIV paths to the port's game paths, mod folder dropped")
check(IOSPortRules.resourceVersion(system: 0, graphics: 0xD000_0000) == 13 && IOSPortRules.versionProblem(name: "a.ytd", version: 13) == nil
      && IOSPortRules.versionProblem(name: "adder.yft", version: 171)?.contains("Enhanced") == true
      && IOSPortRules.versionProblem(name: "x.ydr", version: 160)?.contains("another game version") == true, "port resource versions: Legacy passes, Enhanced and other versions are named")
// Layout, unsupported and PC-only files, Enhanced resource.
let portZip = file("port_layout.zip")
var enhanced = mData; enhanced.replaceSubrange(4..<8, with: Data([5, 0, 0, 0]))
do { let w = try ZipArchiveWriter(creating: portZip)
     try w.add(path: "MyMod/x64e.rpf/levels/gta5/vehicles.rpf/oracle.ytd", data: mData)
     try w.add(path: "MyMod/update/x64/dlcpacks/a80/dlc.rpf/x64/levels/gta5/vehicles.rpf/a80.ytd", data: mData)
     try w.add(path: "MyMod/x64e.rpf/levels/gta5/vehicles.rpf/enh.ytd", data: enhanced)
     try w.add(path: "scripts/NativeUI.dll", data: Data("MZ".utf8))
     try w.add(path: "update/update.rpf/common/data/gameconfig.xml", data: Data("<x/>".utf8))
     _ = try w.finish() }
let portRep = try IOSPortCompatibility.check(portZip)
check(portRep.findings.contains { $0.level == .ignored && $0.path.hasSuffix("a80.ytd") && $0.message.contains("archive within an archive") }, "port: a car inside a DLC pack's vehicles.rpf is reported as left out")
check(portRep.findings.contains { $0.level == .stops && $0.path.hasSuffix("enh.ytd") && $0.message.contains("Enhanced") }, "port: GTA V Enhanced texture dictionary reported as stopping the game")
check(portRep.findings.contains { $0.level == .unsupported && $0.path.hasSuffix("NativeUI.dll") }, "port: .NET script DLL reported as unsupported")
check(portRep.findings.contains { $0.level == .notNeeded && $0.path.hasSuffix("gameconfig.xml") }, "port: gameconfig.xml reported as not needed")
check(!portRep.findings.contains { $0.path.hasSuffix("oracle.ytd") }, "port: a correct car replacement has no finding")
check(IOSPortCompatibility.endOfCentralDirectory(portZip)?.count == 5, "zip end record read (5 members, not ZIP64)")
// NONE archive tables, nested included: reported, then marked OPEN in place on a copy.
let noneRPF = file("none_outer.rpf"); try FileManager.default.copyItem(at: outerURL, to: noneRPF)
do { let h = try FileHandle(forUpdating: noneRPF); defer { try? h.close() }
     let size = UInt64(StudioFiles.size(noneRPF))
     try h.seek(toOffset: 12); try h.write(contentsOf: Data([0, 0, 0, 0]))
     if let t = IOSPortCompatibility.readTable(h, base: 0, fileSize: size), let inner = t.entries.first(where: { $0.name.lowercased().hasSuffix(".rpf") }) {
         try h.seek(toOffset: inner.offset + 12); try h.write(contentsOf: Data([0, 0, 0, 0])) } }
var noneRep = IOSPortReport(); IOSPortCompatibility.scanArchive(noneRPF, label: "none_outer.rpf", into: &noneRep)
check(noneRep.unencryptedArchives.count == 2 && noneRep.findings.filter { $0.level == .stops && $0.fix == .markOpen }.count == 2, "port: NONE tables found in the archive and in its nested archive")
check(noneRep.wrongMagicArchives.count == 2 && noneRep.findings.filter { $0.fix == .gameMagic }.count == 2, "port: 'RPF7' header bytes (not the game's 7FPR) found on both archives")
let noneZip = file("none_mod.zip")
do { let w = try ZipArchiveWriter(creating: noneZip); try w.add(path: "update/x64/dlcpacks/mypack/dlc.rpf", file: noneRPF); _ = try w.finish() }
let noneZipSHA = try StudioHash.sha256Hex(of: noneZip)
let noneReady = try IOSPortCompatibility.makeReady(noneZip, outputDirectory: tmp.appendingPathComponent("port-none"), options: UniversalModEngine.Options())
let fixtureOnly: (IOSPortReport) -> Bool = { r in r.problems.allSatisfy { $0.path.hasSuffix("sample.ytd") && $0.message.contains("version 0") } }
check(noneReady.markedOpen.count == 2 && noneReady.outputURL != nil && noneReady.after.unencryptedArchives.isEmpty && noneReady.after.wrongMagicArchives.isEmpty
      && noneReady.after.problems.count == 2 && fixtureOnly(noneReady.after) && noneReady.before.problems.filter { $0.path.hasSuffix("sample.ytd") }.count == 2,
      "port: makeReady marks both tables OPEN and writes the game's 7FPR header; the re-check only keeps the fixture's version-0 sample.ytd, which the input had too (\(noneReady.markedOpen))")
check(!noneReady.ready, "port: an export with a remaining version problem is not called ready")
check(try StudioHash.sha256Hex(of: noneZip) == noneZipSHA, "port: the input package is untouched")
if let out = noneReady.outputURL, let z = try? ZipArchiveReader(url: out), let e = z.entries.first(where: { $0.path.hasSuffix("dlc.rpf") }) {
    let x = file("none_out.rpf"); try z.extract(e, to: x)
    check(try Data(contentsOf: x).prefix(4) == Data("7FPR".utf8) && RPF7ArchiveValidator.validate(x).isEmpty
          && (try? RPF7ArchiveEditor(url: x, allowSwappedMagic: true).find("x64/mods/assets.rpf")) != nil, "port: the fixed archive still validates and opens with its nested archive")
} else { check(false, "port: OPEN-marked archive found in the export") }
// A texture dictionary of 16 MB or more: left out by the port; makeReady shrinks it pass by pass.
let bigYTD = file("bigcar.ytd"); try synthYTD([SynthTex(name: "bigcar_body", w: 4096, h: 4096, format: 0x35545844, mips: 13)]).write(to: bigYTD)
let bigZip = file("bigcar_mod.zip")
do { let w = try ZipArchiveWriter(creating: bigZip); try w.add(path: "x64e.rpf/levels/gta5/vehicles.rpf/bigcar.ytd", file: bigYTD); _ = try w.finish() }
let bigRep = try IOSPortCompatibility.check(bigZip)
check(bigRep.oversized.count == 1 && bigRep.findings.contains { $0.level == .ignored && $0.fix == .shrinkResource }, "port: \(GraphicsBudget.mb(Int(StudioFiles.size(bigYTD)))) texture dictionary flagged (16 MB limit inside archives)")
var keepBig = UniversalModEngine.Options(); keepBig.policy.maxEdge = 8192
let bigReady = try IOSPortCompatibility.makeReady(bigZip, outputDirectory: tmp.appendingPathComponent("port-big"), options: keepBig)
check(bigReady.ready && bigReady.passes == 2 && bigReady.after.oversized.isEmpty, "port: a second pass with a 2048 px limit brings it under 16 MB (passes \(bigReady.passes), \(bigReady.log))")
if let out = bigReady.outputURL, let z = try? ZipArchiveReader(url: out), let e = z.entries.first(where: { $0.path.hasSuffix("bigcar.ytd") }) {
    let x = file("bigcar_out.ytd"); try z.extract(e, to: x)
    let d = try YTDDocument.open(url: x, data: Data(contentsOf: x))
    check(StudioFiles.size(x) < Int64(IOSPortRules.maxResourceInsideArchive) && d.textures.first?.width == 2048 && d.version == 13, "port: exported dictionary is under 16 MB, 2048 px, still version 13")
} else { check(false, "port: shrunk dictionary found in the export") }
check(try FileManager.default.contentsOfDirectory(atPath: tmp.appendingPathComponent("port-big").path).count == 1, "port: only the final export is left in the output folder")

// MARK: Black Port runtime memory model (rules from the GTA V iOS port's MIT source; not measured in the game)
print("== Black Port runtime: per-format texture costs")
let rtDecoded = BlackPortRuntime(limitMB: 2200, gpuReadsBC: false, source: "test")
let rtNative = BlackPortRuntime(limitMB: 2200, gpuReadsBC: true, source: "test")
func chain(_ w: Int, _ mips: Int, from: Int = 0, _ f: (Int) -> Int) -> Int { (from..<mips).reduce(0) { $0 + f(max(1, w >> $1)) } }
let c5d = BlackPortMemoryModel.cost(name: "a", format: 0x35545844, width: 2048, height: 2048, mips: 12, rt: rtDecoded)
check(c5d.path == .decoded && c5d.topLevelSkipped && c5d.gpuBytes == chain(2048, 12, from: 1) { $0 * $0 * 4 }
      && c5d.storedBytes == chain(2048, 12) { max(1, ($0 + 3) / 4) * max(1, ($0 + 3) / 4) * 16 }, "DXT5 2048² decoded: RGBA8 from level 1 (largest level skipped ≥ 512²)")
let c5n = BlackPortMemoryModel.cost(name: "a", format: 0x35545844, width: 2048, height: 2048, mips: 12, rt: rtNative)
check(c5n.path == .nativeBC && !c5n.topLevelSkipped && c5n.gpuBytes == c5n.storedBytes, "DXT5 where the GPU reads BC: blocks as stored, no skip")
let c1 = BlackPortMemoryModel.cost(name: "a", format: 0x31545844, width: 256, height: 256, mips: 7, rt: rtDecoded)
check(c1.path == .astc && !c1.topLevelSkipped && c1.gpuBytes == 2 * c1.storedBytes, "DXT1 256² (below the skip size) → ASTC 4×4: exactly twice the BC1 bytes")
let c5s = BlackPortMemoryModel.cost(name: "a", format: 0x35545844, width: 256, height: 256, mips: 7, rt: rtDecoded)
check(c5s.gpuBytes == 4 * c5s.storedBytes && c5s.transientBytes == 2 * 256 * 256 * 4, "DXT5 256² decoded: 4× the stored bytes; conversion + upload copy of the top level as transient")
let c4 = BlackPortMemoryModel.cost(name: "a", format: 0x31495441, width: 256, height: 256, mips: 7, rt: rtDecoded)
let c55 = BlackPortMemoryModel.cost(name: "a", format: 0x32495441, width: 256, height: 256, mips: 7, rt: rtDecoded)
check(c4.gpuBytes == 2 * c4.storedBytes && c55.gpuBytes == 2 * c55.storedBytes, "BC4 → R8 and BC5 → RG8: 2× the stored bytes")
var rtLite = rtDecoded; rtLite.lite = true
check(BlackPortMemoryModel.cost(name: "a", format: 0x35545844, width: 256, height: 256, mips: 7, rt: rtLite).topLevelSkipped
      && !BlackPortMemoryModel.cost(name: "a", format: 0x35545844, width: 128, height: 128, mips: 6, rt: rtLite).topLevelSkipped, "Lite build: textures larger than 128×128 lose their largest level")
check(!BlackPortMemoryModel.cost(name: "a", format: 0x35545844, width: 1024, height: 1024, mips: 1, rt: rtDecoded).topLevelSkipped, "a texture without mipmaps keeps its only level")
check(rtDecoded.engineVideoMemoryMB == 640 && BlackPortRuntime(limitMB: 4096, gpuReadsBC: false).engineVideoMemoryMB == 1148
      && BlackPortRuntime(limitMB: 4096, gpuReadsBC: true).engineVideoMemoryMB == 2296, "engine video memory as the port computes it (limit − 1800 MB, halved when BC is decoded, min 640)")
// The texture ceiling is the port's pg_video_memory (halved when BC is decoded, min 640 MB) — see ad2b921.
check(rtDecoded.textureHeadroomMB == rtDecoded.engineVideoMemoryMB
      && BlackPortRuntime(limitMB: 6000, gpuReadsBC: false).textureHeadroomMB * 2 == BlackPortRuntime(limitMB: 6000, gpuReadsBC: true).textureHeadroomMB,
      "texture ceiling follows the port's video memory: halved when BC is decoded")
check(BlackPortPreset.balanced.budgetBytes(rtDecoded, customMB: 0) == Int(Double(640 << 20) * 0.15) && BlackPortPreset.aggressive.budgetBytes(rtDecoded, customMB: 0) == Int(Double(640 << 20) * 0.08)
      && BlackPortPreset.custom.budgetBytes(rtDecoded, customMB: 77) == 77 << 20, "preset budgets: share of the port's texture ceiling; custom in MB")

print("== Black Port runtime: estimates of real resources (nested RPF included)")
let nestedProfile = try ModIntegrity.profile(outerURL, options: UniversalModEngine.Options())
let nestedEst = BlackPortEstimator.estimate(nestedProfile, runtime: rtDecoded)
let bpVeh = nestedEst.files.first { $0.path.hasSuffix("vehshare.ytd") }
let bpVehOK: Bool = {
    guard let v = bpVeh, !v.textures.isEmpty, v.gpuBytes > 0 else { return false }
    let sum = v.textures.reduce(0) { $0 + $1.gpuBytes }
    return v.gpuBytes == sum && v.engineSystemBytes > 0 && v.engineGraphicsBytes > 0
}()
check(bpVehOK, "texture dictionary inside a nested RPF: \(bpVeh?.textures.count ?? 0) texture(s), GPU \(bpVeh?.gpuBytes ?? 0) bytes, engine segments read from its RSC7 header")
check(nestedEst.peak == nestedEst.resident + nestedEst.loadPeak && nestedEst.peak > nestedEst.gpuTextures && nestedEst.archiveStorage > 0,
      "five figures kept apart: archive \(nestedEst.archiveStorage), engine \(nestedEst.engineCounted), GPU \(nestedEst.gpuTextures), CPU conversion \(nestedEst.cpuDecodePeak), peak \(nestedEst.peak)")

print("== Black Port: blood mod with wounds, splatter particles, ground decals and data")
let woundYTD = try synthYTD([SynthTex(name: "wound_bullet_entry", w: 1024, h: 1024, format: 0x35545844, mips: 11, splat: true)])
let bpAssembly = """
<?xml version="1.0" encoding="UTF-8"?>
<package version="2.1" id="{BPT}" target="Five">
  <metadata><name>Blood Port Test</name><version><major>1</major><minor>0</minor></version><author><displayName>YTD Studio tests</displayName></author></metadata>
  <content>
    <archive path="update\\update.rpf" createIfNotExist="False" type="RPF7">
      <add source="fxdecal.ytd">x64\\textures\\fxdecal.ytd</add>
      <add source="bloodfx.dat">common\\data\\effects\\bloodfx.dat</add>
      <add source="ped_damage_wounds.ytd">x64\\models\\cdimages\\peddamage.rpf\\ped_damage_wounds.ytd</add>
      <archive path="x64\\data\\effects\\ptfx.rpf" createIfNotExist="False" type="RPF7">
        <add source="ptfx_blood.ypt">ptfx_blood.ypt</add>
      </archive>
      <archive path="x64\\dlcpacks\\patchday1ng\\dlc.rpf" createIfNotExist="False" type="RPF7">
        <archive path="x64\\data\\effects\\ptfx.rpf" createIfNotExist="False" type="RPF7">
          <add source="ptfx_blood.ypt">core_blood.ypt</add>
        </archive>
      </archive>
    </archive>
    <delete>x64\\old_blood.ytd</delete>
  </content>
</package>
"""
let bpOIV = file("blood_port_test.oiv")
do { let w = try ZipArchiveWriter(creating: bpOIV)
     try w.add(path: "assembly.xml", data: Data(bpAssembly.utf8)); try w.add(path: "content/fxdecal.ytd", data: fxdecal)
     try w.add(path: "content/bloodfx.dat", data: Data(bloodDat.utf8)); try w.add(path: "content/ptfx_blood.ypt", data: ypt)
     try w.add(path: "content/ped_damage_wounds.ytd", data: woundYTD); _ = try w.finish() }
let bpPkg = try OIVPackage.open(bpOIV).0
let bpPlan = PortOIVResolver.plan(bpPkg)
check(bpPlan.contains { $0.gamePath.lowercased() == "x64/textures/fxdecal.ytd" && $0.status == .loads }
      && bpPlan.contains { $0.gamePath.lowercased() == "common/data/effects/bloodfx.dat" && $0.status == .loads }, "OIV: update.rpf paths resolve to the port's loose game files (fxdecal.ytd, bloodfx.dat)")
check(bpPlan.contains { $0.gamePath.lowercased().hasSuffix("dlc.rpf/x64/data/effects/ptfx.rpf/core_blood.ypt") && $0.status == .ignored && $0.message.contains("archive within an archive") },
      "OIV: particles inside a DLC pack's ptfx.rpf are reported as left out by the port")
check(bpPlan.contains { $0.gamePath.lowercased() == "x64/data/effects/ptfx.rpf/ptfx_blood.ypt" && $0.status == .mustReplace }, "OIV: a file inside one archive must replace an existing game file")
check(bpPlan.contains { $0.operation == "delete" && $0.status == .ignored }, "OIV: <delete> reported as not applied by the port")
let bpIndex = PortGameIndex.parse("# game file index v1 1.0.0\nx64/data/effects/ptfx.rpf/ptfx_blood.ypt\nx64/models/cdimages/peddamage.rpf/other.ytd\n")
let bpPlanIdx = PortOIVResolver.plan(bpPkg, index: bpIndex)
check(bpPlanIdx.contains { $0.gamePath.lowercased().hasSuffix("ptfx.rpf/ptfx_blood.ypt") && $0.status == .loads }
      && bpPlanIdx.contains { $0.gamePath.lowercased().hasSuffix("ped_damage_wounds.ytd") && $0.status == .ignored && $0.message.contains("new files") },
      "game file index: replacements confirmed, a brand-new file inside an archive reported as not loaded")
// "@" lines in the port's index are files inside archives within archives: present in the game, but not replaceable.
let atIndex = PortGameIndex.parse("# game file index v1 1.0.0\n@x64/data/effects/ptfx.rpf/ptfx_blood.ypt\n")
check(atIndex.contains("x64/data/effects/ptfx.rpf/ptfx_blood.ypt") && atIndex.isNested("x64/data/effects/ptfx.rpf/ptfx_blood.ypt")
      && PortOIVResolver.plan(bpPkg, index: atIndex).contains { $0.gamePath.lowercased().hasSuffix("ptfx.rpf/ptfx_blood.ypt") && $0.status == .ignored && $0.message.contains("archive within an archive") },
      "game file index: an \"@\" entry (archive inside an archive) is reported as not replaceable, not as loading")
let bpPortRep = try IOSPortCompatibility.check(bpOIV)
check(bpPortRep.findings.contains { $0.level == .ignored && $0.path.contains("core_blood.ypt") }, "the iOS port check now includes the OIV operations it would leave out")
let bpProfile = try ModIntegrity.profile(bpOIV, options: UniversalModEngine.Options(), deep: true)
let bpEst = BlackPortEstimator.estimate(bpProfile, runtime: rtDecoded)
let bpChain = BloodChainAnalyzer.analyze(original: bpProfile, estimate: bpEst, install: bpPlan, portReport: bpPortRep)
check(!bpChain.assets(.groundDecals).isEmpty && !bpChain.assets(.bodyWounds).isEmpty && !bpChain.assets(.splatterParticles).isEmpty && !bpChain.assets(.effectData).isEmpty,
      "blood chain: wounds, splatter particles, ground decals and effect data each found (\(bpChain.assets.map { "\($0.role.rawValue): \($0.path)" }))")
check(bpChain.assets(.groundDecals).first.map { $0.transparentTextures >= 4 && $0.gpuBytes > 0 && $0.gamePath?.lowercased() == "x64/textures/fxdecal.ytd" && $0.validation == .valid } == true,
      "blood chain: fxdecal.ytd listed with its game path, transparency, GPU memory and status")
check(bpChain.assets(.effectData).first.map { $0.references.contains("blood_pool_decal") && $0.references.contains("blood_splatter_atlas") } == true
      && bpChain.assets(.groundDecals).first?.referencedBy.contains { $0.hasSuffix("bloodfx.dat") } == true, "blood chain: data → decal texture references, both directions")
check(bpChain.runtimeNotes.contains { $0.contains("particleQuality=0") }, "blood chain: the port's particle-quality setting is reported with the evidence")
// Missing dependency and invalid resource in an export.
var lostExport = bpProfile
if let k = lostExport.files.keys.first(where: { $0.hasSuffix("fxdecal.ytd") }) { lostExport.files[k]?.textures?.removeAll { $0.name == "blood_pool_decal" } }
if let k = lostExport.files.keys.first(where: { $0.hasSuffix("ped_damage_wounds.ytd") }) { lostExport.files[k]?.openError = "bad page map" }
let lostChain = BloodChainAnalyzer.analyze(original: bpProfile, estimate: bpEst, install: bpPlan, exported: lostExport)
check(lostChain.assets(.groundDecals).first?.validation == .missing && lostChain.roleStatus(.groundDecals) == .missing
      && lostChain.assets(.bodyWounds).first?.validation == .invalid, "blood validation: a texture lost in an export → missing; an export that doesn't open → invalid")
// Oversized particle dictionary inside an archive.
var bigPt = bpProfile
if let k = bigPt.files.keys.first(where: { $0.hasSuffix("ptfx_blood.ypt") }) {
    let f = bigPt.files[k]!
    bigPt.files[k] = FileRequirement(path: f.path, category: f.category, bytes: 20 << 20, sha256: f.sha256, textures: f.textures, declaredGraphics: f.declaredGraphics, declaredSystem: f.declaredSystem)
}
let bigChain = BloodChainAnalyzer.analyze(original: bigPt, estimate: BlackPortEstimator.estimate(bigPt, runtime: rtDecoded), install: bpPlan)
check(bigChain.assets(.splatterParticles).contains { $0.validation == .notLoaded && $0.notes.contains { $0.contains("16 MB") } }, "blood validation: a 20 MB particle dictionary inside ptfx.rpf is reported as not loading")

print("== Black Port presets: Balanced and Aggressive meet their own budgets")
let bpBase = UniversalModEngine.Options()
let bpBal = try BlackPortOptimizer.optimize(bpOIV, outputDirectory: tmp.appendingPathComponent("bp-bpBal"), runtime: rtDecoded, preset: .balanced, base: bpBase)
let bpAgg = try BlackPortOptimizer.optimize(bpOIV, outputDirectory: tmp.appendingPathComponent("bp-bpAgg"), runtime: rtDecoded, preset: .aggressive, base: bpBase)
check(bpBal.before.peak > bpBal.budget, "fixture is over the Balanced budget before (\(GraphicsBudget.mb(bpBal.before.peak)) > \(GraphicsBudget.mb(bpBal.budget)))")
check(bpBal.withinBudget && bpBal.outputURL != nil, "Balanced: export within \(GraphicsBudget.mb(bpBal.budget)) (estimated peak \(GraphicsBudget.mb(bpBal.after?.peak ?? -1)), \(bpBal.passes) pass(es))")
check(bpAgg.withinBudget && bpAgg.outputURL != nil, "Aggressive: export within \(GraphicsBudget.mb(bpAgg.budget)) (estimated peak \(GraphicsBudget.mb(bpAgg.after?.peak ?? -1)))")
let bpDiffer = try StudioHash.sha256Hex(of: bpAgg.outputURL!) != StudioHash.sha256Hex(of: bpBal.outputURL!)
check((bpAgg.after?.peak ?? 0) < (bpBal.after?.peak ?? 0) && (bpAgg.after?.gpuTextures ?? 0) < (bpBal.after?.gpuTextures ?? 0) && bpDiffer, "Aggressive produces a different, smaller-memory export than Balanced")
check((bpBal.after?.gpuTextures ?? Int.max) < bpBal.before.gpuTextures && (bpBal.after?.archiveStorage ?? Int.max) < bpBal.before.archiveStorage,
      "smaller archive AND lower decoded GPU memory: \(GraphicsBudget.mb(bpBal.before.gpuTextures)) → \(GraphicsBudget.mb(bpBal.after?.gpuTextures ?? 0))")
check(bpBal.port?.optimize?.integrity?.passed == true, "Balanced export passes functionality verification")
let balProfile = try ModIntegrity.profile(bpBal.outputURL!, options: UniversalModEngine.Options(), deep: true)
let balChain = BloodChainAnalyzer.analyze(original: bpProfile, estimate: bpBal.after!, install: bpPlan, exported: balProfile)
check([BloodRole.groundDecals, .bodyWounds, .effectData].allSatisfy { balChain.roleStatus($0) == .valid }, "Balanced export: wounds, ground decals and data still present, transparency kept")
let aggProfile = try ModIntegrity.profile(bpAgg.outputURL!, options: UniversalModEngine.Options())
let aggDecal = aggProfile.files.first { $0.key.hasSuffix("fxdecal.ytd") }?.value.textures ?? []
check(aggDecal.count == 6 && aggDecal.allSatisfy { max($0.width, $0.height) >= 256 && ($0.mips > 1 || $0.width >= 256) }
      && aggDecal.filter { $0.name.contains("blood") || $0.name.contains("decal") }.allSatisfy { TextureFormatInfo.hasAlpha($0.format) || $0.format == 0x31545844 || $0.format == 0x32495441 },
      "Aggressive: every decal texture kept, none below 256 px, alpha formats kept (\(aggDecal.map { "\($0.name) \($0.width)" }))")
check(bpAgg.steps.allSatisfy { $0.toEdge >= 256 || !($0.texture.contains("blood") || $0.texture.contains("decal") || $0.texture.contains("wound")) }, "planner never takes blood/decal/wound textures below their floor")
let impossible = try BlackPortOptimizer.optimize(bpOIV, outputDirectory: tmp.appendingPathComponent("bp-imp"), runtime: rtDecoded, preset: .custom, customMB: 2, base: bpBase)
check(!impossible.withinBudget && !impossible.overBudgetResponsible.isEmpty && impossible.log.contains { $0.contains("Still over the budget") },
      "an impossible budget is reported with the responsible files, not called a success")

let keepKey = bpEst.files.first { $0.path.hasSuffix("fxdecal.ytd") }!.path
let keepPlan = BlackPortPlanner.plan(bpEst, budget: 1 << 20, existing: [keepKey: ["blood_splatter_atlas": 0]])
check(!keepPlan.steps.contains { $0.texture == "blood_splatter_atlas" } && keepPlan.caps[keepKey]?["blood_splatter_atlas"] == 0, "planner: a texture the user marked 'keep' is never reduced")
print("== Black Port: game log feedback")
let portLog = """
[12:00:01] Video memory for the engine: 1148 MB (memory limit 4096 MB, BC textures decoded).
Mods: ptfx_blood.ypt is over 16 MB; not supported inside archives yet, ignored.
Mods: x64/dlcPacks/patchday1ng/dlc.rpf/x64/data/effects/ptfx.rpf/core_blood.ypt is inside an archive within an archive; not supported yet, ignored.
Realistic Blood FX is switched off: fxdecal.ytd needs 42.5 MB of graphics memory
Mods: installed Blood Port Test (4 files, 0 edits) from blood_port_test.oiv.
"""
let la = PortLogParser.parse(portLog)
check(la.limitMB == 4096 && la.gpuReadsBC == false && la.videoMemoryMB == 1148, "log: memory limit, BC decoding and engine video memory read")
check(la.failingFiles.isSuperset(of: ["ptfx_blood.ypt", "core_blood.ypt", "fxdecal.ytd"]) && la.findings.contains { $0.kind == .needsMemory && $0.megabytes == 42.5 },
      "log: the blamed files and the memory a message asks for are extracted")
let calibrated = la.apply(to: rtDecoded)
check(calibrated.limitMB == 4096 && calibrated.source.contains("log"), "log calibrates the runtime")
let logCaps = PortLogParser.caps(for: la, estimate: bpEst, existing: [:])
let wk = bpEst.files.first { $0.path.hasSuffix("ped_damage_wounds.ytd") }?.path ?? ""
check(logCaps.matched.contains { $0.hasSuffix("fxdecal.ytd") } && logCaps.caps[wk] == nil
      && (logCaps.caps.first { $0.key.hasSuffix("fxdecal.ytd") }?.value.values.allSatisfy { $0 >= 256 } ?? false),
      "log feedback: only the blamed files get smaller caps (never below the floor); working assets are left alone")
check(PortLogParser.parse("EXC_RESOURCE RESOURCE_TYPE_MEMORY (limit=3072 MB)\nzstd: not enough memory").findings.filter { $0.kind == .outOfMemory }.count == 2, "log: out-of-memory crash lines recognised")

print("== Black Port: per-file graphics limit learned from the port's refusal (Blood of the Fallen fxdecal regression)")
// Reproduces the reported failure with original synthetic assets: a decal dictionary that is far under the mod-wide
// Balanced budget, so Balanced leaves it alone, while the port refuses the whole file ("needs 99 MB of graphics
// memory, too much to load") and every decal in it disappears. Most decals are already at the 256 px floor.
var refusalTex: [SynthTex] = (0..<20).map { SynthTex(name: String(format: "blood_splat_%02d", $0), w: 256, h: 256, format: 0x35545844, mips: 9, splat: true) }
refusalTex += (0..<4).map { SynthTex(name: "blood_pool_\($0)", w: 512, h: 512, format: 0x35545844, mips: 10, splat: true) }
refusalTex += [SynthTex(name: "bullet_hole_decal", w: 128, h: 128, format: 0x31545844, mips: 8, splat: true),
               SynthTex(name: "fx_blood_spray_single", w: 512, h: 512, format: 0x35545844, mips: 1, splat: true)]
let refusalURL = file("fxdecal.ytd")
try synthYTD(refusalTex).write(to: refusalURL)
let rBal = try BlackPortOptimizer.optimize(refusalURL, outputDirectory: tmp.appendingPathComponent("bp-refusal-bal"), runtime: rtDecoded, preset: .balanced, base: bpBase)
let rBalFig = rBal.after?.files.first?.graphicsFigure ?? 0
check(rBal.withinBudget && rBalFig > 0 && rBalFig >= (rBal.before.files.first?.graphicsFigure ?? 0) * 9 / 10,
      "root cause reproduced: Balanced is a mod-wide budget (\(GraphicsBudget.mb(rBal.budget))) — the decal file stays at \(GraphicsBudget.mb(rBalFig)) and nothing tells it the port refuses the file")
let refusalLog = PortLogParser.parse("x64/textures/fxdecal.ytd needs 99 MB of graphics memory, too much to load. Run make_mod_rpf.py on a computer.")
check(refusalLog.findings.contains { $0.kind == .needsMemory && $0.megabytes == 99 && $0.file == "fxdecal.ytd" } && refusalLog.findings.contains { $0.kind == .pcOnlyStep },
      "log: the port's per-file refusal (file, 99 MB) and the make_mod_rpf.py mention are read")
var rule = PortFileMemoryRule()
check(rule.targetBytes == nil && rule.summary.hasPrefix("No per-file limit"), "no per-file limit is invented before the port refuses a file")
// The fixture is smaller than the real 99 MB file; the port's figure for it is taken as 4× YTD Studio's (as if it
// counted DXT5 decoded to RGBA8) to exercise the calibration. The real ratio comes from the user's own log.
let reportedMB = (Double(rBalFig) * 4 / 1_048_576 * 10).rounded() / 10
let scaledLog = PortLogParser.parse(String(format: "x64/textures/fxdecal.ytd needs %.1f MB of graphics memory, too much to load", reportedMB))
let added = rule.record(scaledLog, loaded: rBal.after)
let ratio = rule.ratio ?? 0
check(added.count == 1 && added[0].modelBytes == rBalFig && abs(ratio - reportedMB * 1_048_576 / Double(rBalFig)) < 1e-6 && abs(ratio - 4) < 0.05,
      "calibration: port figure ÷ YTD Studio figure for the same exported file = \(String(format: "%.3f", ratio))")
check(rule.portCeilingMB == reportedMB / 2 && rule.targetBytes.map { abs(Double($0) - reportedMB / 2 * 1_048_576 / ratio) < 2 } == true,
      "target = half of the refused figure (an upper bound, no exact limit assumed), converted to YTD Studio's measure: \(GraphicsBudget.mb(rule.targetBytes ?? 0))")
check(rule.record(scaledLog, loaded: rBal.after).isEmpty, "the same refusal recorded twice is kept once")
let rFix = try BlackPortOptimizer.optimize(refusalURL, outputDirectory: tmp.appendingPathComponent("bp-refusal-fix"), runtime: rtDecoded, preset: .balanced, base: bpBase, fileRule: rule)
let rFixFig = rFix.after?.files.first?.graphicsFigure ?? Int.max
check(rFix.withinFileLimit && rFix.fileLimit == rule.targetBytes && rFixFig <= rule.targetBytes! && rFixFig < rBalFig,
      "fixed: fxdecal.ytd \(GraphicsBudget.mb(rBalFig)) → \(GraphicsBudget.mb(rFixFig)) (limit \(GraphicsBudget.mb(rule.targetBytes ?? 0))); in the port's measure ≈ \(String(format: "%.1f", Double(rFixFig) * ratio / 1_048_576)) MB vs \(reportedMB) MB refused")
let rChanges = rFix.textureChanges
check(rChanges.count == refusalTex.count && rFix.validation?.passed == true && rFix.port?.optimize?.integrity?.passed == true,
      "every texture kept and re-read from the export (\(rChanges.count)/\(refusalTex.count)); format, mips and transparency validated")
check(rChanges.allSatisfy { max($0.widthAfter, $0.heightAfter) >= PortFileMemoryRule.minimumEdge && abs($0.transparencyAfter - $0.transparencyBefore) <= 0.15 && $0.formatAfter == $0.formatBefore }
      && rChanges.filter { $0.mipsBefore > 1 }.allSatisfy { $0.mipsAfter > 1 },
      "decals not dropped: none below \(PortFileMemoryRule.minimumEdge) px, alpha coverage within 15 points, formats and mip chains kept")
check(rChanges.contains { $0.name.hasPrefix("blood_splat") && $0.widthAfter < 256 } && rFix.steps.contains { $0.toEdge < 256 },
      "floors give way only for the refused file: 256 px decals reduced because a refused file shows none of them")
check(rChanges.contains { $0.method.contains("dropped") } && rChanges.first { $0.name == "fx_blood_spray_single" }.map { $0.method.contains("resampled") || $0.method == "unchanged" } == true,
      "report names the method: mip levels dropped (no re-encode) vs resampled single-level texture")
if verbose { for c in rChanges { print("   " + c.line) } }
// A second refusal tightens the ceiling again; the planner never ignores "keep".
let secondLog = PortLogParser.parse(String(format: "x64/textures/fxdecal.ytd needs %.1f MB of graphics memory, too much to load", Double(rFixFig) * ratio / 1_048_576 + 0.3))
var rule2 = rule; rule2.record(secondLog, loaded: rFix.after)
check((rule2.portCeilingMB ?? 99) < (rule.portCeilingMB ?? 0) && (rule2.targetBytes ?? Int.max) < (rule.targetBytes ?? 0), "a new refusal lowers the target again (\(GraphicsBudget.mb(rule2.targetBytes ?? 0)))")
let rEst = rBal.before
let keepName = rEst.files[0].path
let keepPlan2 = BlackPortPlanner.plan(rEst, budget: Int.max, existing: [keepName: ["blood_pool_0": 0]], fileLimit: 1 << 16)
check(!keepPlan2.steps.contains { $0.texture == "blood_pool_0" } && keepPlan2.overFileLimit == [keepName] && keepPlan2.steps.allSatisfy { $0.toEdge >= PortFileMemoryRule.minimumEdge },
      "an impossible per-file limit: \"keep\" honoured, nothing below \(PortFileMemoryRule.minimumEdge) px, the file reported as still over")
let noRule = BlackPortPlanner.plan(rEst, budget: Int.max)
check(noRule.steps.isEmpty && noRule.overFileLimit.isEmpty, "without a refusal or a limit of yours nothing changes (no invented limit)")
// The Mod Optimizer's Automatic per-file budget uses the learned limit when it is lower.
rule.save()
check(GraphicsBudget.automaticBytes <= rule.targetBytes!, "Mod Optimizer Automatic budget follows the learned per-file limit (\(GraphicsBudget.mb(GraphicsBudget.automaticBytes)))")
UserDefaults.standard.removeObject(forKey: PortFileMemoryRule.key)

// MARK: Memory controller, diagnostics, crash reports (synthetic measurements; no device)
print("== Memory governor: states, headroom, admission, safe pause")
func snap(limitMB: UInt64, availMB: UInt64) -> MemorySnapshot {
    MemorySnapshot(physicalRAM: 8 << 30, availableToProcess: availMB << 20, footprint: (limitMB - availMB) << 20, kernelPeak: nil, source: "test")
}
let gov = MemoryGovernor(policy: MemoryPolicy())
check(gov.policy.headroom(limit: 3072 << 20) == UInt64(Double(3072 << 20) * 0.15) && gov.policy.headroom(limit: 6144 << 20) == UInt64(Double(6144 << 20) * 0.15)
      && gov.policy.headroom(limit: 600 << 20) == 150 << 20, "headroom scales with this device's limit (15 %, at least 150 MB), not a fixed 600 MB")
check(gov.state(for: snap(limitMB: 3072, availMB: 2500)) == .normal && gov.state(for: snap(limitMB: 3072, availMB: 1300)) == .caution
      && gov.state(for: snap(limitMB: 3072, availMB: 700)) == .low && gov.state(for: snap(limitMB: 3072, availMB: 200)) == .critical,
      "states from measured availability: Normal → Caution → Low → Critical")
check(MemoryState.normal.concurrency == 2 && MemoryState.low.concurrency == 1 && MemoryState.critical.concurrency == 0
      && MemoryState.low.chunkBytes < MemoryState.normal.chunkBytes, "lower states reduce concurrency and chunk size")
gov.setSampler { snap(limitMB: 3072, availMB: 2500) }
check(gov.admit(.texture(width: 4096, height: 4096, storedBytes: 22 << 20)) == .proceed(concurrency: 2, chunkBytes: 8 << 20), "a 4096² texture is admitted when memory is plentiful")
gov.setSampler { snap(limitMB: 3072, availMB: 500) }
if case .wait = gov.admit(.resource(inflatedBytes: 300 << 20)) { check(true, "a 600 MB job waits when only 500 MB is available") } else { check(false, "a 600 MB job waits when only 500 MB is available") }
if case .refuse = gov.admit(OperationEstimate(label: "huge", peakBytes: 4 << 30)) { check(true, "a job larger than the whole limit is refused with an explanation") } else { check(false, "huge job refused") }
check(gov.admit(.streamed("copy", chunk: 1 << 20)) == .proceed(concurrency: 1, chunkBytes: 1 << 20), "streamed work still runs in Low memory, one at a time, with 1 MB chunks")
// Safe pause: caches purged first, then the job continues when memory recovers.
var purgedCaches = 0
let recovering = AtomicFlag()
gov.registerPurger("test") { purgedCaches += 1 }
var calls = 0
gov.setSampler { calls += 1; return calls < 6 ? snap(limitMB: 3072, availMB: 400) : snap(limitMB: 3072, availMB: 2400) }
var pauses: [String] = []
let resumed = try gov.waitUntilAdmitted(.resource(inflatedBytes: 200 << 20), timeout: 5, interval: 0.01) { pauses.append($0) }
check(purgedCaches == 1 && !pauses.isEmpty && pauses[0].contains("Safe pause") && resumed.concurrency >= 1, "safe pause: caches released, work waits, then resumes when memory is back (\(pauses.count) pause sample(s))")
_ = recovering
gov.setSampler { snap(limitMB: 3072, availMB: 300) }
expectThrows("safe pause stops safely after its timeout") { _ = try gov.waitUntilAdmitted(.resource(inflatedBytes: 200 << 20), timeout: 0.1, interval: 0.01) }
let cancelledFlag = CancelFlag(); cancelledFlag.set()
expectThrows("safe pause honours cancel") { _ = try gov.waitUntilAdmitted(.resource(inflatedBytes: 200 << 20), cancel: cancelledFlag, timeout: 5, interval: 0.01) }
// Memory warning → Recovery, then back to Normal.
gov.setSampler { snap(limitMB: 3072, availMB: 2500) }
gov.recoveryInterval = 0.2
gov.noteMemoryWarning(source: "test warning")
check(gov.currentState == .recovery && gov.warnings == 1 && purgedCaches >= 2, "memory warning: caches released, Recovery state (one job at a time)")
Thread.sleep(forTimeInterval: 0.25)
check(gov.currentState == .normal, "Recovery ends when the warning is old and memory is plentiful")
let probe = MemoryProbe.snapshot()
#if os(Linux)
check(probe.physicalRAM > 0 && (probe.footprint ?? 0) > 0 && probe.availableToProcess == nil && probe.source.contains("Linux"),
      "real probe on Linux: resident set measured (\(MemoryGovernor.mb(probe.footprint ?? 0))), per-process availability reported as not measurable")
#else
check(probe.physicalRAM > 0 && (probe.footprint ?? 0) > 0 && probe.source.contains("phys_footprint"),
      "real probe on Darwin: phys_footprint measured (\(MemoryGovernor.mb(probe.footprint ?? 0))), source \(probe.source)")
#endif

print("== Memory governor: simulated low memory during a real optimisation")
MemoryGovernor.shared.setSampler { snap(limitMB: 2048, availMB: 120) }
MemoryGovernor.shared.pauseTimeout = 0.2
let lowSHA = try StudioHash.sha256Hex(of: bpOIV)
var lowErr = ""
do { _ = try UniversalModEngine.optimize(bpOIV, outputDirectory: tmp.appendingPathComponent("lowmem"), options: bpBase) } catch { lowErr = error.localizedDescription }
let lowSHA2 = try StudioHash.sha256Hex(of: bpOIV)
check(lowErr.contains("waiting for memory") && lowSHA2 == lowSHA
      && ((try? FileManager.default.contentsOfDirectory(atPath: tmp.appendingPathComponent("lowmem").path)) ?? []).isEmpty,
      "critical memory: the job pauses, then stops safely — no partial export, original untouched (\(lowErr.prefix(90))…)")
MemoryGovernor.shared.setSampler(MemoryProbe.snapshot)
MemoryGovernor.shared.pauseTimeout = 60
check(UniversalModEngine.memoryEstimate(UniversalModEngine.StagedFile(path: "update/update.rpf", url: outerURL)).chunked, "archives are planned as streamed work, not as whole-file loads")

print("== Diagnostics journal: stages, interrupted runs, unfinished exports")
let jURL = file("diag/journal.jsonl")
let journal = StudioDiagnostics(url: jURL)
journal.record(.launch)
journal.record(.stageBegin, stage: "Optimise a.oiv: Rebuilding", snapshot: snap(limitMB: 3072, availMB: 2000))
journal.record(.stageEnd, stage: "Optimise a.oiv: Rebuilding")
journal.record(.background)
journal.record(.launch)
check(journal.previousRun()?.endedCleanly == true && journal.previousRun()?.summary.contains("background") == true, "previous run with no open work: reported as ended cleanly")
journal.record(.stageBegin, stage: "Optimise big.oiv: Rebuilding", snapshot: snap(limitMB: 3072, availMB: 90))
journal.record(.exportBegin, detail: "big_optimized.oiv")
journal.record(.launch)
let prevRun = journal.previousRun()
check(prevRun?.endedCleanly == false && prevRun?.openStage == "Optimise big.oiv: Rebuilding" && prevRun?.unfinishedExport == "big_optimized.oiv"
      && prevRun?.summary.contains("consistent with iOS ending the app for memory") == true && prevRun?.summary.contains("confirm") == true,
      "interrupted run: open stage, unfinished export and low memory reported — as 'consistent with', not as a proven cause")
journal.maxBytes = 4096
for i in 0..<200 { journal.record(.note, detail: "line \(i)") }
check(StudioFiles.size(jURL) < 8192 && journal.entries().last?.detail == "line 199", "journal stays bounded and keeps the newest lines")

print("== Crash and JetsamEvent reports")
let jetsam = """
{"bug_type":"298","timestamp":"2026-12-17 21:04:11.00 +0000","os_version":"iPhone OS 18.2"}
{"pageSize":16384,"largestProcess":"YTDPocketViewer","processes":[{"name":"SpringBoard","rpages":9000},{"name":"YTDPocketViewer","rpages":180000,"reason":"per-process-limit"}]}
"""
let ja = CrashReportParser.parse(jetsam)
check(ja.kind == .jetsam && ja.reason == "per-process-limit" && ja.footprintBytes == 180000 * 16384 && ja.summary.contains("its own memory limit"),
      "jetsam report: YTD Studio went over its per-process limit (\(MemoryGovernor.mb(ja.footprintBytes ?? 0)))")
let pressure = CrashReportParser.parse("{\"bug_type\":\"298\"}\n{\"largestProcess\":\"GTA5\",\"processes\":[{\"name\":\"YTDPocketViewer\",\"rpages\":1000,\"reason\":\"vm-pageshortage\"}]}")
check(pressure.reason == "vm-pageshortage" && pressure.summary.contains("GTA5"), "jetsam report: system-wide shortage, largest process named")
let trap = CrashReportParser.parse("{\"bug_type\":\"309\",\"app_name\":\"YTDPocketViewer\"}\n{\"procName\":\"YTDPocketViewer\",\"exception\":{\"type\":\"EXC_BREAKPOINT\",\"signal\":\"SIGTRAP\"}}")
check(trap.kind == .swiftTrap && trap.summary.contains("not memory"), "crash report: Swift runtime trap distinguished from a memory termination")
let dog = CrashReportParser.parse("{\"bug_type\":\"309\"}\n{\"procName\":\"YTDPocketViewer\",\"exception\":{\"type\":\"EXC_CRASH\",\"signal\":\"SIGKILL\"},\"termination\":{\"namespace\":\"FRONTBOARD\",\"code\":2343432205}}")
check(dog.kind == .watchdog, "crash report: watchdog (0x8badf00d) — main thread blocked")
check(CrashReportParser.parse("Process: YTDPocketViewer [123]\nException Type:  EXC_BAD_ACCESS (SIGSEGV)\n").kind == .badAccess
      && CrashReportParser.parse("hello").kind == .unknown, "legacy text crash report read; unrelated text not guessed at")

print("== Storage: hundreds of entries, repeated refresh, duplicates, in-use protection")
let many = file("storage-many")
let mroots = StudioStorage.Roots(projects: many.appendingPathComponent("Projects"), inbox: many.appendingPathComponent("Inbox"),
                                 exports: many.appendingPathComponent("Exports"), temporary: many.appendingPathComponent("tmp"))
for i in 0..<300 {
    let d = mroots.inbox.appendingPathComponent(UUID().uuidString); try fmS.createDirectory(at: d, withIntermediateDirectories: true)
    try Data(repeating: UInt8(i % 7), count: 1000 + i).write(to: d.appendingPathComponent("mod\(i).ytd"))
}
let dupA = mroots.exports.appendingPathComponent(UUID().uuidString), dupB = mroots.exports.appendingPathComponent(UUID().uuidString)
try fmS.createDirectory(at: dupA, withIntermediateDirectories: true); try fmS.createDirectory(at: dupB, withIntermediateDirectories: true)
try fxdecal.write(to: dupA.appendingPathComponent("fxdecal_optimized.ytd")); try fxdecal.write(to: dupB.appendingPathComponent("fxdecal_optimized.ytd"))
let t0 = Date()
let scan1 = StudioStorage.scan(mroots)
let scanTime = Date().timeIntervalSince(t0)
let scan2 = StudioStorage.scan(mroots), scan3 = StudioStorage.scan(mroots)
check(scan1.items(.staged).count == 300 && scan2.items.count == scan1.items.count && scan3.items.count == scan1.items.count,
      "300 staged entries listed; refreshing twice lists exactly the same \(scan1.items.count) items (scan \(String(format: "%.2f", scanTime)) s)")
check(scan1.items(.staged).allSatisfy { $0.primaryFile != nil && $0.fileType == "YTD" } && scan1.items(.export).count == 2, "cards get file type and the file inside each folder from metadata")
let dups = StudioStorage.possibleDuplicates(scan1.items)
check(dups.count == 1 && dups[0].count == 2 && StudioStorage.confirmDuplicate(dups[0][0].primaryFile!, dups[0][1].primaryFile!), "duplicate detection: the two identical exports found and confirmed byte for byte")
// Re-staging the same file reuses the staged copy.
let anyStaged = scan1.items(.staged)[0].primaryFile!
let print0 = StudioStorage.quickFingerprint(anyStaged)!
check(StudioStorage.existingStagedCopy(name: anyStaged.lastPathComponent, fingerprint: print0, roots: mroots) == anyStaged
      && StudioStorage.scan(mroots).items(.staged).count == 300 && StudioStorage.isStagedCopy(anyStaged, roots: mroots)
      && !StudioStorage.isStagedCopy(dupA.appendingPathComponent("fxdecal_optimized.ytd"), roots: mroots),
      "importing the same file again reuses its staged copy (no duplicate entry); exports are never treated as staged copies")
// Delete while another operation uses it.
let busyTemp = mroots.temporary.appendingPathComponent("ModOptimize-running"); try fmS.createDirectory(at: busyTemp.appendingPathComponent("x"), withIntermediateDirectories: true)
try Data(repeating: 3, count: 5000).write(to: busyTemp.appendingPathComponent("x/member.ytd"))
ActiveWorkRegistry.shared.add(busyTemp.appendingPathComponent("x"))
let busyItem = StudioStorage.scan(mroots).items(.temporary).first { $0.name == "ModOptimize-running" }
check(busyItem?.inUse == true, "a temporary folder with a running job inside is listed as in use")
expectThrows("deleting a temporary folder another operation is using is refused") { _ = try StudioStorage.delete(busyItem!, roots: mroots) }
check(StudioStorage.deleteTemporary(mroots, minimumAge: 0).count == 0 && fmS.fileExists(atPath: busyTemp.path), "bulk temporary cleanup skips work in use")
ActiveWorkRegistry.shared.remove(busyTemp.appendingPathComponent("x"))
check(StudioStorage.deleteTemporary(mroots, minimumAge: 0).count == 1, "after the job ends, its temporary folder can be removed")
// Two screens holding the same staged copy.
let shared = scan1.items(.staged)[1].primaryFile!
ActiveWorkRegistry.shared.add(shared); ActiveWorkRegistry.shared.add(shared)
check(StudioStorage.release(importedCopy: shared, policy: .temporaryOnly, roots: mroots) == 0 && fmS.fileExists(atPath: shared.path), "a staged copy another screen still uses is kept on release")
check(StudioStorage.release(importedCopy: shared, policy: .temporaryOnly, roots: mroots) > 0 && !fmS.fileExists(atPath: shared.path), "released by the last screen: removed")

print("== Export: no extra copies, verification, cancel, bounded memory")
let expSrc = dupA.appendingPathComponent("fxdecal_optimized.ytd")
let st = try ExportPipeline.stageForPicker(expSrc, filename: "fxdecal.ytd")
let inodeA = (try fmS.attributesOfItem(atPath: expSrc.path)[.systemFileNumber] as? NSNumber)?.uint64Value
let inodeB = (try fmS.attributesOfItem(atPath: st.url.path)[.systemFileNumber] as? NSNumber)?.uint64Value
check(st.temporary && inodeA != nil && inodeA == inodeB, "renamed export handed to the sheet as a hard link: no data copied")
check(try ExportPipeline.stageForPicker(expSrc, filename: "fxdecal_optimized.ytd").temporary == false, "same name: the export itself, no stand-in")
ExportPipeline.discardStandIn(st.url)
check(!fmS.fileExists(atPath: st.url.path) && fmS.fileExists(atPath: expSrc.path), "stand-in removed after the sheet; the export stays")
let savedOK = file("saved-ok.ytd"); try fxdecal.write(to: savedOK)
let savedBad = file("saved-bad.ytd"); try fxdecal.prefix(1000).write(to: savedBad)
check(ExportPipeline.verify(saved: savedOK, expected: expSrc, fullHash: true) == .verified(Int64(fxdecal.count))
      && ExportPipeline.verify(saved: savedBad, expected: expSrc) == .sizeMismatch(expected: Int64(fxdecal.count), found: 1000)
      && ExportPipeline.verify(saved: file("never-written.ytd"), expected: expSrc) == .unreadable,
      "a save is reported as successful only when the destination has the export's exact size")
// A large export: 96 MB member streamed; resident memory sampled while zipping.
let bigMember = file("big/levels.rpf"); try fmS.createDirectory(at: bigMember.deletingLastPathComponent(), withIntermediateDirectories: true)
do { fmS.createFile(atPath: bigMember.path, contents: nil); let h = try FileHandle(forWritingTo: bigMember); let block = Data(repeating: 0x5A, count: 1 << 20); for _ in 0..<96 { try h.write(contentsOf: block) }; try h.close() }
let rss0 = MemoryProbe.snapshot().footprint ?? 0
final class PeakBox: @unchecked Sendable { var peak: UInt64 = 0; var stop = false }
let peakBox = PeakBox()
let sampler = Thread { while !peakBox.stop { peakBox.peak = max(peakBox.peak, MemoryProbe.snapshot().footprint ?? 0); Thread.sleep(forTimeInterval: 0.005) } }
sampler.start()
let bigExportZip = try ExportPipeline.zipItems([bigMember.deletingLastPathComponent(), expSrc], into: file("bigzip"), name: "big.zip")
peakBox.stop = true; Thread.sleep(forTimeInterval: 0.02)
let grew = peakBox.peak > rss0 ? peakBox.peak - rss0 : 0
let bigEntries = try ZipArchiveReader(url: bigExportZip).entries.count
check(StudioFiles.size(bigExportZip) > 96 << 20 && bigEntries == 2 && grew < 48 << 20,
      "96 MB export zipped with bounded memory: resident set grew \(MemoryGovernor.mb(grew)) (not a full copy), ZIP reopened and checked")
let cancelZip = CancelFlag(); cancelZip.set()
expectThrows("cancelling an export stops it") { _ = try ExportPipeline.zipItems([expSrc], into: file("bigzip"), name: "cancelled.zip", cancel: cancelZip) }
check(!fmS.fileExists(atPath: file("bigzip/cancelled.zip").path), "a cancelled export leaves no partial file")

print("== Fit to memory budget: one dictionary in memory at a time")
let fitDir = file("fit"); try fmS.createDirectory(at: fitDir, withIntermediateDirectories: true)
try fxdecal.write(to: fitDir.appendingPathComponent("fxdecal.ytd")); try woundYTD.write(to: fitDir.appendingPathComponent("wounds.ytd"))
let fitSHA = try StudioHash.sha256Hex(of: fitDir.appendingPathComponent("fxdecal.ytd"))
let preview = try MemoryFit.run(folder: fitDir, budget: 8 << 20, maxEdge: 4096, minEdge: 256, resample: true, apply: false)
let fitSHA2 = try StudioHash.sha256Hex(of: fitDir.appendingPathComponent("fxdecal.ytd"))
check(preview.hasPrefix("Preview") && fitSHA2 == fitSHA, "preview plans without touching files")
let applied = try MemoryFit.run(folder: fitDir, budget: 8 << 20, maxEdge: 4096, minEdge: 256, resample: true, apply: true)
let fitDoc = try YTDDocument.open(url: fitDir.appendingPathComponent("fxdecal.ytd"), data: Data(contentsOf: fitDir.appendingPathComponent("fxdecal.ytd")))
check(applied.hasPrefix("Applied") && !applied.contains("STILL OVER") && fitDoc.textures.count == 6 && fitDoc.textures.allSatisfy { max($0.width, $0.height) >= 256 },
      "applied: both dictionaries within 8 MB, every texture kept, none below 256 px (\(applied.split(separator: "\n").first ?? ""))")

print("== Black Port: safety margin, per-category floors, re-read validation")
var prot = BlackPortProtection(); prot.safetyMarginPercent = 20
let marg = try BlackPortOptimizer.optimize(bpOIV, outputDirectory: tmp.appendingPathComponent("bp-margin"), runtime: rtDecoded, preset: .balanced, base: bpBase, protection: prot)
check(marg.planningTarget == Int(Double(marg.budget) * 0.8) && marg.withinSafetyMargin && (marg.after?.peak ?? .max) <= marg.planningTarget,
      "20 % safety margin: planned to \(GraphicsBudget.mb(marg.planningTarget)), estimated peak \(GraphicsBudget.mb(marg.after?.peak ?? 0))")
let bpTextureTotal = bpProfile.files.values.reduce(0) { $0 + ($1.textures?.count ?? 0) }   // 6 decals + 1 wound + 1 in the particle dictionary
check(marg.validation?.passed == true && bpTextureTotal == 8 && marg.validation?.texturesChecked == bpTextureTotal, "export re-read: \(marg.validation?.texturesChecked ?? 0) textures keep format, mips, alpha and size (\(marg.validation?.issues ?? []))")
var strict = BlackPortProtection(); strict.bloodDecals = 1024; strict.bloodTextures = 0
let strictRes = try BlackPortOptimizer.optimize(bpOIV, outputDirectory: tmp.appendingPathComponent("bp-strict"), runtime: rtDecoded, preset: .aggressive, base: bpBase, protection: strict)
let strictProfile = try ModIntegrity.profile(strictRes.outputURL!, options: UniversalModEngine.Options())
let sDecal = strictProfile.files.first { $0.key.hasSuffix("fxdecal.ytd") }?.value.textures ?? []
let sWound = strictProfile.files.first { $0.key.hasSuffix("ped_damage_wounds.ytd") }?.value.textures ?? []
check(sDecal.allSatisfy { max($0.width, $0.height) >= min(1024, 4096) || max($0.width, $0.height) == 512 && $0.name == "bullet_hole_decal" } && sWound.first?.width == 1024,
      "per-category floors: decals kept ≥ 1024 px (bullet_hole_decal is 512 originally), wound textures never reduced (\(sDecal.map { "\($0.name) \($0.width)" }))")
check(!strictRes.withinBudget ? !strictRes.overBudgetResponsible.isEmpty : true, "if the protected set can't fit, the result says so with the responsible files")
check(strictRes.steps.allSatisfy { !$0.texture.contains("wound") }, "never-reduce category is never planned")
// No runtime reduction although the file got smaller.
let fakeBefore = ModRuntimeEstimate(runtime: rtDecoded, files: [FileRuntimeCost(path: "a.ytd", role: nil, archiveBytes: 10 << 20, engineSystemBytes: 0, engineGraphicsBytes: 0, gpuBytes: 8 << 20, loadTransientBytes: 0, textures: [])])
let fakeAfter = ModRuntimeEstimate(runtime: rtDecoded, files: [FileRuntimeCost(path: "a.ytd", role: nil, archiveBytes: 6 << 20, engineSystemBytes: 0, engineGraphicsBytes: 0, gpuBytes: 8 << 20, loadTransientBytes: 0, textures: [])])
let noRed = BlackPortValidation.check(original: ModFunctionalityProfile(), exported: ModFunctionalityProfile(), before: fakeBefore, after: fakeAfter)
check(noRed.noRuntimeReduction.first?.contains("smaller") == true && noRed.noRuntimeReduction.first?.contains("unchanged") == true,
      "a smaller file whose GPU memory didn't drop is reported as NOT reducing the runtime allocation")

print("== Blood Effect Dependency Inspector")
// With the game file index, so a brand-new file inside peddamage.rpf is known to be left out by the port.
let insp = BloodEffectInspector.inspect(original: bpProfile, estimate: bpEst, install: bpPlanIdx, portReport: bpPortRep)
func cat(_ c: BloodEffectCategory, in e: [BloodInspectorEntry]) -> BloodInspectorEntry { e.first { $0.category == c }! }
check(BloodEffectCategory.allCases.count == 8 && !cat(.bodyWounds, in: insp).found.isEmpty && !cat(.groundDecals, in: insp).found.isEmpty
      && !cat(.bloodSplatter, in: insp).found.isEmpty && !cat(.bloodPools, in: insp).found.isEmpty && !cat(.surfaceImpacts, in: insp).found.isEmpty
      && !cat(.particleEffects, in: insp).found.isEmpty, "inspector separates wounds, splatter, ground decals, impacts, particles and pools")
check(cat(.particleEffects, in: insp).blockers.contains { $0.contains("core_blood.ypt") } && cat(.bloodSplatter, in: insp).blockers.contains { $0.contains("core_blood.ypt") }
      && cat(.bodyWounds, in: insp).blockers.isEmpty == false,
      "the exact blockers are named: DLC particles left out by the port (splatter), a new file inside peddamage.rpf (wounds)")
check(cat(.textureDependencies, in: insp).required.contains("blood_pool_decal") && cat(.bloodPools, in: insp).required.contains("blood_pool_decal")
      && cat(.shaderMaterial, in: insp).notes.first?.contains("hash") == true, "data references listed as requirements; shader links reported as not checkable (not guessed)")
// Missing dependency and broken reference.
let brokenDat = bloodDat + "BLOOD_MIST blood_mist_decal 0.4 30\n"
let brokenOIV = file("broken_blood.oiv")
do { let w = try ZipArchiveWriter(creating: brokenOIV)
     try w.add(path: "assembly.xml", data: Data(botfOIVAssembly.utf8)); try w.add(path: "content/fxdecal.ytd", data: fxdecal)
     try w.add(path: "content/bloodfx.dat", data: Data(brokenDat.utf8)); try w.add(path: "content/ptfx_blood.ypt", data: ypt); _ = try w.finish() }
let brokenProfile = try ModIntegrity.profile(brokenOIV, options: UniversalModEngine.Options(), deep: true)
let brokenEst = BlackPortEstimator.estimate(brokenProfile, runtime: rtDecoded)
var lostPool = brokenProfile
if let k = lostPool.files.keys.first(where: { $0.hasSuffix("fxdecal.ytd") }) { lostPool.files[k]?.textures?.removeAll { $0.name == "blood_pool_decal" } }
let inspB = BloodEffectInspector.inspect(original: brokenProfile, estimate: brokenEst, exported: lostPool)
check(cat(.textureDependencies, in: inspB).missing.contains("blood_mist_decal"), "missing dependency: blood_mist_decal is referenced but no dictionary in the mod has it")
check(cat(.textureDependencies, in: inspB).brokenReferences == ["blood_pool_decal"] && cat(.groundDecals, in: inspB).status == "Blocked",
      "broken reference: blood_pool_decal lost in an export blocks the ground decals")
// Balanced keeps the blood chain whole.
let balInsp = BloodEffectInspector.inspect(original: bpProfile, estimate: bpBal.after!, install: [], exported: balProfile)
check(cat(.groundDecals, in: balInsp).blockers.isEmpty && cat(.groundDecals, in: balInsp).structurallyValid == true
      && cat(.textureDependencies, in: balInsp).brokenReferences.isEmpty && !cat(.groundDecals, in: balInsp).changedByOptimization.isEmpty,
      "Balanced export: ground decals changed (reduced) but structurally valid, no reference broken, nothing removed")
check(BloodEffectInspector.markdown(insp).contains("Not tested in Black Port"), "inspector report says what was not tested")

// MARK: Audio optimisation: GTA ADPCM, resampling, AWC rebuild, weapon audio, RPF/OIV
print("== Audio optimisation: ADPCM codec and resampler")
func tone(_ hz: Double, rate: Int, seconds: Double, amp: Double = 12_000, decay: Double = 0, noise: Double = 0, seed: UInt64 = 1) -> [Int16] {
    var x = seed
    return (0..<Int(Double(rate) * seconds)).map { i in
        x = x &* 6364136223846793005 &+ 1442695040888963407
        let n = (Double(Int64(bitPattern: x) >> 40) / Double(1 << 23)) * noise
        let env = decay > 0 ? exp(-Double(i) / (Double(rate) * decay)) : 1
        return Int16(max(-32768, min(32767, (amp * sin(2 * Double.pi * hz * Double(i) / Double(rate)) + n) * env)))
    }
}
func crossings(_ x: [Int16]) -> Int { zip(x, x.dropFirst()).filter { ($0 < 0) != ($1 < 0) }.count }
check(GTAADPCM.encodedBytes(samples: 4088) == 2048 && GTAADPCM.encodedBytes(samples: 4089) == 2048 + 5 && GTAADPCM.encodedBytes(samples: 0) == 0,
      "ADPCM size: 4088 samples per 2048-byte block, partial final block")
let sine48 = tone(1_000, rate: 48_000, seconds: 0.5)
let adp = GTAADPCM.encode(sine48)
let adpBack = try GTAADPCM.decode(adp, samples: sine48.count)
check(adp.count == GTAADPCM.encodedBytes(samples: sine48.count) && adpBack.count == sine48.count && AudioOptimizer.snr(sine48, adpBack) > 25,
      "GTA ADPCM round trip: 4:1, \(String(format: "%.1f", AudioOptimizer.snr(sine48, adpBack))) dB SNR on a 1 kHz tone")
let odd = tone(440, rate: 32_000, seconds: 0.25) + [1_234]   // 8001 samples: crosses a block boundary, odd count
let oddBack = try GTAADPCM.decode(GTAADPCM.encode(odd), samples: odd.count)
check(odd.count % 2 == 1 && odd.count > 4088 && oddBack.count == odd.count && AudioOptimizer.snr(odd, oddBack) > 25, "ADPCM: odd sample count across a block boundary decodes to the same length")
expectThrows("ADPCM data shorter than its sample count is refused") { _ = try GTAADPCM.decode(adp.prefix(100), samples: sine48.count) }
let down = PCMResampler.resample(sine48, from: 48_000, to: 24_000)
check(down.count == 12_000 && abs(crossings(down) - crossings(sine48)) <= 2, "resampler: 48 → 24 kHz keeps duration (\(down.count) samples) and pitch (zero crossings \(crossings(down)) vs \(crossings(sine48)))")
let high = tone(20_000, rate: 48_000, seconds: 0.2)
let alias = PCMResampler.resample(high, from: 48_000, to: 24_000)
let rms = { (x: [Int16]) -> Double in sqrt(x.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(max(1, x.count))) }
check(rms(alias) < rms(high) * 0.05, "resampler: a 20 kHz tone is filtered out at 24 kHz instead of aliasing (\(Int(rms(alias))) vs \(Int(rms(high))) RMS)")

print("== Audio optimisation: synthetic weapon audio bank (AWC)")
// Built byte by byte (independently of AWCContainer.write): each stream = format (+ peak/markers/granular) + data.
struct TStream { var id: UInt32; var rate: Int; var samples: [Int16]; var codec: UInt8 = 0; var loop: Int32 = -1; var markers: [UInt32] = []; var granular = false; var peak = false }
func makeAWC(_ ss: [TStream], flags: UInt16 = 0xFF00, chunkIndices: Bool = false) -> Data {
    var chunks: [[(UInt8, Data)]] = []
    for s in ss {
        var f = Data(count: s.peak ? 24 : 20)
        f.writeUInt32LE(UInt32(s.samples.count), at: 0); f.writeUInt32LE(UInt32(bitPattern: s.loop), at: 4); f.writeUInt16LE(UInt16(s.rate), at: 8)
        f[19] = s.codec; if s.peak { f.writeUInt32LE(0xABCD_0000, at: 20) }
        var c: [(UInt8, Data)] = [(0xFA, f)]
        if s.peak { c.append((0x36, Data(count: 2 * max(0, (s.samples.count - 4096) / 4096)))) }
        if !s.markers.isEmpty { var m = Data(); for (i, o) in s.markers.enumerated() { var e = Data(count: 16); e.writeUInt32LE(0x1000 + UInt32(i), at: 0); e.writeUInt32LE(7, at: 4); e.writeUInt32LE(o, at: 8); m.append(e) }; c.append((0xBD, m)) }
        if s.granular { c.append((0x5A, Data(repeating: 0x11, count: 24))) }
        c.append((0x55, s.codec == 4 ? GTAADPCM.encode(s.samples) : AudioOptimizer.pcm16Data(s.samples)))
        chunks.append(c)
    }
    let n = chunks.reduce(0) { $0 + $1.count }
    let head = 16 + (chunkIndices ? 2 * ss.count : 0) + 4 * ss.count + 8 * n
    var body = Data(), offsets: [[Int]] = []
    for c in chunks { offsets.append(c.map { ch in let o = head + body.count; body.append(ch.1); return o }) }
    var d = Data(count: 16)
    d.writeUInt32LE(0x5441_4441, at: 0); d.writeUInt16LE(1, at: 4); d.writeUInt16LE(flags | (chunkIndices ? 1 : 0), at: 6); d.writeUInt32LE(UInt32(ss.count), at: 8); d.writeUInt32LE(UInt32(head), at: 12)
    if chunkIndices { var k = 0; for c in chunks { var e = Data(count: 2); e.writeUInt16LE(UInt16(k), at: 0); d.append(e); k += c.count } }
    for (i, s) in ss.enumerated() { var e = Data(count: 4); e.writeUInt32LE(s.id | UInt32(chunks[i].count) << 29, at: 0); d.append(e) }
    for (i, c) in chunks.enumerated() { for (j, ch) in c.enumerated() { d.append(chunk(ch.0, ch.1.count, offsets[i][j])) } }
    d.append(body)
    return d
}
let gunshot = TStream(id: 0x0A11_0001, rate: 48_000, samples: tone(180, rate: 48_000, seconds: 0.35, amp: 20_000, decay: 0.06, noise: 9_000), peak: true)
let reload = TStream(id: 0x0A11_0002, rate: 44_100, samples: tone(900, rate: 44_100, seconds: 0.8, amp: 6_000, noise: 1_500, seed: 7), markers: [0, 22_050, 30_000])
let autoLoop = TStream(id: 0x0A11_0003, rate: 44_100, samples: tone(140, rate: 44_100, seconds: 1.2, amp: 15_000, noise: 7_000, seed: 3), loop: 0)
let suppressed = TStream(id: 0x0A11_0004, rate: 48_000, samples: tone(300, rate: 48_000, seconds: 0.3, amp: 8_000, decay: 0.05, noise: 2_000, seed: 9), granular: true)
let shell = TStream(id: 0x0A11_0005, rate: 32_000, samples: tone(2_500, rate: 32_000, seconds: 0.25, amp: 5_000, decay: 0.08, seed: 11), codec: 4)
let bank = makeAWC([gunshot, reload, autoLoop, suppressed, shell], chunkIndices: true)
let bankParsed = try AWCContainer.parse(bank)
check(bankParsed.streams.count == 5 && bankParsed.hasChunkIndices && AudioEngine.awc(bank).streams.count == 5, "synthetic weapon bank: 5 streams (gunshot, reload, automatic-fire loop, suppressed, shell ADPCM) read by both readers")
let reWritten = try AWCContainer.parse(bankParsed.write())
check(reWritten.streams.map(\.id) == bankParsed.streams.map(\.id) && reWritten.streams.flatMap { $0.chunks.map(\.data) } == bankParsed.streams.flatMap { $0.chunks.map(\.data) },
      "AWC writer: an unchanged container re-reads with identical streams and chunk contents")
check(AudioOptimizer.optimizeAWC(bank, name: "w.awc", settings: AudioSettings.preset(.original)).data == nil, "Original Quality: audio untouched")
let bal = AudioOptimizer.optimizeAWC(bank, name: "weapons.awc", settings: AudioSettings.preset(.balanced))
let balOut = try AWCContainer.parse(bal.data ?? Data())
func fmtOf(_ c: AWCContainer, _ id: UInt32) -> AWCFormat? { c.streams.first { $0.id == id }?.chunks.first { $0.type == 0xFA }.flatMap { AWCFormat($0.data) } }
func chunkOf(_ c: AWCContainer, _ id: UInt32, _ t: UInt8) -> Data? { c.streams.first { $0.id == id }?.chunks.first { $0.type == t }?.data }
let gF = fmtOf(balOut, gunshot.id)!, rF = fmtOf(balOut, reload.id)!, sF = fmtOf(balOut, suppressed.id)!, eF = fmtOf(balOut, shell.id)!
// The automatic-fire loop (105 840 of the bank's bytes) is kept byte-for-byte, so the bank shrinks by about 44 %, not 4:1.
check(bal.data != nil && bal.bytesAfter < bank.count * 6 / 10 && balOut.streams.map(\.id) == bankParsed.streams.map(\.id) && balOut.hasChunkIndices,
      "Balanced: weapon bank \(bank.count) → \(bal.bytesAfter) bytes, every stream id kept in order")
check(gF.codec == 4 && gF.sampleRate == 32_000 && abs(gF.durationSeconds - 0.35) < 1.0 / 32_000 + 1e-9 && (gF.peak ?? 0) >> 16 == 0xABCD,
      "gunshot: PCM 48 kHz → GTA ADPCM 32 kHz, duration kept (\(String(format: "%.4f", gF.durationSeconds)) s), peak's upper field kept")
let gunDecoded = try GTAADPCM.decode(chunkOf(balOut, gunshot.id, 0x55)!, samples: Int(gF.samples))
check(gunDecoded.count == Int(gF.samples) && chunkOf(balOut, gunshot.id, 0x36)!.count == 2 * max(0, (Int(gF.samples) - 4096) / 4096), "gunshot: output decodes to its sample count; peak table recomputed for the new length")
let mk = chunkOf(balOut, reload.id, 0xBD)!
check(rF.sampleRate == 32_000 && rF.codec == 4 && mk.count == 48 && mk.le32Test(8 + 16) == UInt32((22_050.0 * 32_000 / 44_100).rounded()) && mk.le32Test(8) == 0,
      "reload: 44.1 → 32 kHz, marker sample offsets scaled with it (22050 → \(mk.le32Test(24)))")
check(balOut.streams.first { $0.id == autoLoop.id }!.chunks.map(\.data) == bankParsed.streams.first { $0.id == autoLoop.id }!.chunks.map(\.data),
      "automatic-fire loop (loop point set): stream kept byte-for-byte")
check(sF.sampleRate == 48_000 && sF.codec == 4 && chunkOf(balOut, suppressed.id, 0x5A) == Data(repeating: 0x11, count: 24),
      "suppressed shot with granular timing data: rate kept at 48 kHz, codec converted, granular chunk unchanged")
check(eF.codec == 4 && eF.sampleRate == 32_000 && chunkOf(balOut, shell.id, 0x55) == chunkOf(bankParsed, shell.id, 0x55), "shell casing already ADPCM at 32 kHz: unchanged")
check(bal.verification.count >= 3 && bal.verification.contains { $0.contains("dB SNR") }, "every changed stream re-opened and decoded after the rebuild (\(bal.verification.count) checks)")
// An AWC stores the rate in 16 bits, so 64 kHz is the highest rate a real AWC can carry (96 kHz is tested with WAV below).
let ultra96 = makeAWC([TStream(id: 7, rate: 64_000, samples: tone(1_000, rate: 64_000, seconds: 0.2))])
let ul = AudioOptimizer.optimizeAWC(ultra96, name: "hi.awc", settings: AudioSettings.preset(.ultra))
check(ul.data.flatMap { try? AWCContainer.parse($0) }.flatMap { fmtOf($0, 7) }.map { $0.codec == 0 && $0.sampleRate == 48_000 } == true, "Ultra: 64 kHz PCM → 48 kHz PCM, no codec change")
var cust = AudioSettings(); cust.quality = .custom; cust.convertPCMToADPCM = true; cust.maxOutputBytes = 6_000
let smallAWC = AudioOptimizer.optimizeAWC(makeAWC([gunshot]), name: "g.awc", settings: cust)
check((smallAWC.data?.count ?? .max) <= 6_000 || smallAWC.notes.contains { $0.contains("quality floor") }, "Custom size target: sample rate lowered step by step until it fits, or the quality floor is reported")
var enc = bank; enc[0] ^= 0x33
check(AudioOptimizer.optimizeAWC(enc, name: "e.awc", settings: AudioSettings.preset(.balanced)).data == nil
      && AudioOptimizer.optimizeAWC(enc, name: "e.awc", settings: AudioSettings.preset(.balanced)).notes.contains { $0.contains("encrypted") }, "encrypted AWC: reported, preserved")
let multi = makeAWC([gunshot], flags: 0xFF04)
check(AudioOptimizer.optimizeAWC(multi, name: "m.awc", settings: AudioSettings.preset(.balanced)).notes.contains { $0.contains("multichannel") }, "multichannel streamed AWC: reported, preserved")
var be = bank; be.writeUInt32LE(0x4144_4154, at: 0)
check(AudioOptimizer.optimizeAWC(be, name: "c.awc", settings: AudioSettings.preset(.balanced)).notes.contains { $0.contains("big-endian") }, "console AWC: reported, preserved")
// A large bank: 40 automatic-fire style streams of 2 s at 48 kHz.
let bigBank = makeAWC((0..<40).map { TStream(id: 0x0B00_0000 + UInt32($0), rate: 48_000, samples: tone(150 + Double($0) * 10, rate: 48_000, seconds: 2, amp: 14_000, noise: 5_000, seed: UInt64($0) + 20)) })
let bigStart = Date()
let bigRes = AudioOptimizer.optimizeAWC(bigBank, name: "big.awc", settings: AudioSettings.preset(.high))
check(bigRes.data != nil && Double(bigRes.bytesAfter) < Double(bigBank.count) * 0.27 && bigRes.verification.count == 40,
      "large weapon bank: \(GraphicsBudget.mb(bigBank.count)) → \(GraphicsBudget.mb(bigRes.bytesAfter)) (High: ADPCM, 48 kHz kept), 40 streams decoded and checked in \(String(format: "%.1f", Date().timeIntervalSince(bigStart))) s")

print("== Audio optimisation: WAV, weapon audio inspector, RPF and OIV")
func wav24(rate: Int, seconds: Double, channels: Int) -> Data {
    let n = Int(Double(rate) * seconds)
    var d = Data("RIFF".utf8); d.append(Data(count: 4)); d.append(Data("WAVEfmt ".utf8))
    var h = Data(count: 20); h.writeUInt32LE(16, at: 0); h.writeUInt16LE(1, at: 4); h.writeUInt16LE(UInt16(channels), at: 6); h.writeUInt32LE(UInt32(rate), at: 8)
    h.writeUInt32LE(UInt32(rate * 3 * channels), at: 12); h.writeUInt16LE(UInt16(3 * channels), at: 16); h.writeUInt16LE(24, at: 18); d.append(h)
    d.append(Data("data".utf8)); var l = Data(count: 4); l.writeUInt32LE(UInt32(n * 3 * channels), at: 0); d.append(l)
    let t = tone(700, rate: rate, seconds: seconds)
    for i in 0..<n { for _ in 0..<channels { let v = Int32(t[i]) << 8; d.append(UInt8(v & 0xFF)); d.append(UInt8((v >> 8) & 0xFF)); d.append(UInt8((v >> 16) & 0xFF)) } }
    return d
}
let w24 = wav24(rate: 96_000, seconds: 0.25, channels: 2)
let wr24 = AudioOptimizer.optimizeWAV(w24, name: "shot.wav", settings: AudioSettings.preset(.high))
let wBack = AudioEngine.wav(wr24.data ?? Data())
check(wr24.data != nil && wBack.channels == 2 && wBack.sampleRate == 48_000 && abs((wBack.durationSeconds ?? 0) - 0.25) < 0.0001 && wr24.bytesAfter < w24.count / 2,
      "WAV 24-bit 96 kHz stereo → 16-bit 48 kHz stereo: channels and duration kept, re-read")
check(AudioOptimizer.optimizeWAV(wav(rate: 32_000, seconds: 0.2), name: "ok.wav", settings: AudioSettings.preset(.balanced)).data == nil, "WAV already within the settings: untouched")
let audDir = file("weapon-audio-mod"); try fmS.createDirectory(at: audDir.appendingPathComponent("x64/audio/sfx"), withIntermediateDirectories: true)
let dupBank = makeAWC([gunshot, TStream(id: gunshot.id, rate: 48_000, samples: tone(200, rate: 48_000, seconds: 0.1))])
var truncated = makeAWC([shell]); truncated.removeLast(200)
try bank.write(to: audDir.appendingPathComponent("x64/audio/sfx/weapons_player_pistol.awc"))
try dupBank.write(to: audDir.appendingPathComponent("x64/audio/sfx/weapons_dup.awc"))
try truncated.write(to: audDir.appendingPathComponent("x64/audio/sfx/weapons_trunc.awc"))
try enc.write(to: audDir.appendingPathComponent("x64/audio/sfx/vanilla_encrypted.awc"))
var skippedAudio: [String] = []
let collected = WeaponAudioInspector.collect(audDir, work: file("aud-work"), skipped: &skippedAudio)
let war = WeaponAudioInspector.inspect(collected)
check(war.files.count == 4 && war.files.filter(\.weapon).count == 3 && war.decodedBytes > 0, "weapon audio inspector: 4 containers found, 3 weapon-related, decoded PCM estimated")
check(war.findings.contains { $0.severity == .problem && $0.message.contains("appears twice") }, "inspector: duplicate stream id (invalid resource ID) is a problem")
check(war.findings.contains { $0.severity == .problem && $0.message.contains("truncated") }, "inspector: truncated ADPCM data is a problem")
check(war.findings.contains { $0.path.contains("vanilla_encrypted") && $0.message.contains("encrypted") }, "inspector: encrypted container identified, not guessed")
check(war.findings.contains { $0.message.contains("more than one container") }, "inspector: the same stream id in two containers is reported")
check(WeaponAudioInspector.markdown(war).contains("Nothing here was tested in game"), "inspector report states what was not tested")
// Gun-sound mod as it ships: an RPF of AWCs inside an OIV, with a REL sound-definition file.
let sfxRPF = file("WEAPONS_PLAYER.rpf")
let awcFile = file("weapons_player_pistol.awc"); try bank.write(to: awcFile)
let relFile = file("weapons_game.dat151.rel"); try Data((0..<300).map { UInt8($0 % 251) }).write(to: relFile)
try RPF7ArchiveWriter.write(files: [RPF7WriteFile(path: "weapons_player_pistol.awc", sourceURL: awcFile), RPF7WriteFile(path: "weapons_ar.awc", sourceURL: awcFile)], to: sfxRPF)
let gunAssembly = """
<?xml version="1.0" encoding="utf-8"?>
<package version="2.2" id="{00000000-0000-0000-0000-000000000001}" target="Five">
  <metadata><name>Synthetic Gun Sounds</name><version><major>1</major><minor>0</minor></version><author><displayName>test</displayName></author></metadata>
  <content>
    <add source="WEAPONS_PLAYER.rpf">x64\\audio\\sfx\\WEAPONS_PLAYER.rpf</add>
    <add source="weapons_game.dat151.rel">update\\x64\\dlcpacks\\patchday1ng\\dlc.rpf\\x64\\audio\\weapons_game.dat151.rel</add>
  </content>
</package>
"""
let gunOIV = file("Synthetic Gun Sounds.oiv")
do { let w = try ZipArchiveWriter(creating: gunOIV); try w.add(path: "assembly.xml", data: Data(gunAssembly.utf8)); try w.add(path: "content/WEAPONS_PLAYER.rpf", file: sfxRPF, compress: true); try w.add(path: "content/weapons_game.dat151.rel", file: relFile, compress: true); _ = try w.finish() }
let gunSHA = try StudioHash.sha256Hex(of: gunOIV)
var gunOpts = UniversalModEngine.Options(); gunOpts.audio = AudioSettings.preset(.balanced); gunOpts.verifyExport = false
let gunRes = try UniversalModEngine.optimize(gunOIV, outputDirectory: file("gun-out"), options: gunOpts)
check(try StudioHash.sha256Hex(of: gunOIV) == gunSHA, "gun-sound OIV: the original is never modified")
if let gout = gunRes.outputURL {
    let gz = try ZipArchiveReader(url: gout)
    check(try gz.data(gz.entry("assembly.xml")!) == Data(gunAssembly.utf8) && (try gz.data(gz.entry("content/weapons_game.dat151.rel")!)) == (try Data(contentsOf: relFile)),
          "gun-sound OIV: assembly.xml and the REL sound definitions byte-identical")
    let rpfOut = file("gun-rebuilt.rpf"); try gz.data(gz.entry("content/WEAPONS_PLAYER.rpf")!).write(to: rpfOut)
    check(RPF7ArchiveValidator.validate(rpfOut, allowSwappedMagic: true).isEmpty, "gun-sound OIV: rebuilt WEAPONS_PLAYER.rpf passes archive validation")
    let ged = try RPF7ArchiveEditor(url: rpfOut, workDirectory: file("gun-ed"), allowSwappedMagic: true)
    let members = ged.walk().filter { $0.name.hasSuffix(".awc") }
    var allADPCM = members.count == 2
    for m in members { let u = file("gm-" + m.name); try ged.extract(m, to: u); let c = try AWCContainer.parse(try Data(contentsOf: u)); allADPCM = allADPCM && fmtOf(c, gunshot.id)?.codec == 4 && c.streams.count == 5 }
    ged.cleanup()
    check(allADPCM && gunRes.outputBytes < gunRes.inputBytes, "gun-sound OIV: both AWCs inside the RPF rebuilt (ADPCM, 5 streams each), export smaller (\(gunRes.inputBytes) → \(gunRes.outputBytes) bytes)")
    check(gunRes.log.contains { $0.contains("AWC audio container(s) rebuilt") }, "gun-sound OIV: the processing log names the rebuilt audio")
} else { check(false, "gun-sound OIV produced an output: \(gunRes.log)") }
var noAudio = UniversalModEngine.Options(); noAudio.verifyExport = false
let untouched = try UniversalModEngine.optimize(gunOIV, outputDirectory: file("gun-out2"), options: noAudio)
check(untouched.outputURL == nil, "default settings (audio Original Quality): the gun-sound OIV is not rewritten")
let cancelAudio = CancelFlag(); cancelAudio.set()
expectThrows("cancelling an audio optimisation stops it") { _ = try UniversalModEngine.optimize(gunOIV, outputDirectory: file("gun-out3"), options: gunOpts, cancel: cancelAudio) }

print("== OIV installation preview, processing manifest, capability registry")
let gunPreview = try OIVInstallPreview.make(gunOIV)
check(gunPreview.name == "Synthetic Gun Sounds" && gunPreview.version.hasPrefix("1") && gunPreview.author == "test" && gunPreview.fileCount == 2 && gunPreview.additions.count == 2,
      "OIV preview: name, version, author, 2 content files, 2 additions read from assembly.xml without extracting")
check(!gunPreview.gameIndexUsed && gunPreview.markdown.contains("unknown without the game's file index") && gunPreview.estimatedPeakMemory > 0 && gunPreview.estimatedStorageBytes >= gunPreview.contentBytes,
      "OIV preview: replace-vs-add stated as unknown without the game index; storage and processing memory estimated")
let gunIndex = PortGameIndex.parse("# game file index v1\nx64/audio/sfx/weapons_player.rpf\n")
check(try OIVInstallPreview.make(gunOIV, index: gunIndex).gameIndexUsed, "OIV preview with the port's game file index")
let badAsm = gunAssembly.replacingOccurrences(of: "<add source=\"weapons_game.dat151.rel\">", with: "<add source=\"missing.rel\">")
let badOIV = file("bad-gun.oiv")
do { let w = try ZipArchiveWriter(creating: badOIV); try w.add(path: "assembly.xml", data: Data(badAsm.utf8)); try w.add(path: "content/WEAPONS_PLAYER.rpf", file: sfxRPF, compress: true); _ = try w.finish() }
let badPreview = try OIVInstallPreview.make(badOIV)
check(badPreview.missingSources.contains("missing.rel") && !badPreview.canInstallCompletely, "OIV preview: a missing content file is listed and the install is marked incomplete")
let manifest = ProcessingManifest.markdown(gunRes, title: "gun")
check(gunRes.items.allSatisfy { manifest.contains($0.path) } && manifest.contains("never set by YTD Studio"), "processing manifest lists every file the engine saw (\(gunRes.items.count)) and never claims Black Port testing")
check(FormatSupport.table.allSatisfy { !$0.confirmedInBlackPort } && FormatSupport.table.first { $0.ext == "awc" }?.capabilities.contains(.rebuild) == true
      && FormatSupport.table.first { $0.ext == "rel" }?.capabilities.contains(.modify) == false && FormatSupport.table.first { $0.ext == "ybn" }?.capabilities.contains(.modify) == false,
      "capability registry: AWC rebuildable, REL and collision never modified, nothing marked confirmed in Black Port")

print("== Port log: PC-only step, unencrypted audio archive, missing sound definitions; streamed DEFLATE")
let pcLog = PortLogParser.parse("""
Mods: x64/textures/fxdecal.ytd needs 300 MB of graphics memory. A smaller version can be made on a computer from the download's lower-resolution files (make_mod_rpf.py import-oiv --use)
Mods: x64/audio/sfx/WEAPONS_PLAYER.rpf: Unencrypted archives no longer supported
Failed to find addoncar_game.dat151
""")
check(pcLog.findings.contains { $0.kind == .pcOnlyStep } && PortLogParser.advice(pcLog.findings.first { $0.kind == .pcOnlyStep }!).contains("not needed"),
      "port log: the make_mod_rpf.py suggestion is recognised and answered with the on-device step, not repeated to the user")
check(pcLog.findings.contains { $0.kind == .unencryptedArchive && $0.file == "WEAPONS_PLAYER.rpf" } && pcLog.findings.contains { $0.kind == .soundDefinitionMissing },
      "port log: an audio archive saved without encryption and a missing dat151 sound definition are told apart (neither is a bitrate problem)")
let bigCompressible = file("compressible-8mb.bin")
do { fmS.createFile(atPath: bigCompressible.path, contents: nil); let h = try FileHandle(forWritingTo: bigCompressible); for i in 0..<8 { try h.write(contentsOf: Data(repeating: UInt8(i), count: 1 << 20)) }; try h.close() }
let szURL = file("streamed-deflate.zip")
do { let w = try ZipArchiveWriter(creating: szURL); try w.add(path: "big.bin", file: bigCompressible, compress: true); _ = try w.finish() }
let szr = try ZipArchiveReader(url: szURL)
let szU = file("streamed-back.bin"); try szr.extract(szr.entry("big.bin")!, to: szU)
let szSame = try StudioHash.sha256Hex(of: szU) == StudioHash.sha256Hex(of: bigCompressible)
check(szr.entry("big.bin")!.method == 8 && StudioFiles.size(szURL) < 1 << 20 && szSame,
      "ZIP: an 8 MB member is DEFLATE-compressed in bounded chunks (\(StudioFiles.size(szURL)) bytes) and extracts byte-identical (large members are no longer stored uncompressed)")


print("== Texture codec: decode → filter → encode (BC1/BC2/BC3/BC4/BC5, uncompressed)")
// Original synthetic scene, rendered in linear light with area sampling: soft colour, thin bright lines and a decal-like
// disc whose alpha falls off at the rim.
func codecScene(_ u: Double, _ v: Double) -> (Double, Double, Double, Double) {
    let d = hypot(u - 0.5, v - 0.5)
    let r = 120 + 80 * sin(u * 9) * cos(v * 5) + (abs(sin((u + v) * 40)) < 0.08 ? 60 : 0)
    return (min(255, r), 40 + 30 * cos(v * 11), 30 + 25 * sin(u * 7), d < 0.32 ? 255.0 : (d < 0.38 ? 255 * (0.38 - d) / 0.06 : 0))
}
func renderScene(_ n: Int, ss: Int) -> RGBAImage {
    func lin(_ c: Double) -> Double { let x = c / 255; return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
    func srgb(_ l: Double) -> UInt8 { let c = l <= 0.0031308 ? l * 12.92 : 1.055 * pow(l, 1 / 2.4) - 0.055; return UInt8(max(0, min(255, (c * 255).rounded()))) }
    var img = RGBAImage(width: n, height: n)
    for y in 0..<n { for x in 0..<n {
        var acc = (0.0, 0.0, 0.0, 0.0)
        for sy in 0..<ss { for sx in 0..<ss {
            let c = codecScene((Double(x) + (Double(sx) + 0.5) / Double(ss)) / Double(n), (Double(y) + (Double(sy) + 0.5) / Double(ss)) / Double(n))
            acc.0 += lin(c.0) * c.3; acc.1 += lin(c.1) * c.3; acc.2 += lin(c.2) * c.3; acc.3 += c.3
        } }
        let o = (y * n + x) * 4, inv = acc.3 > 0 ? 1 / acc.3 : 0
        img.pixels[o] = srgb(acc.0 * inv); img.pixels[o + 1] = srgb(acc.1 * inv); img.pixels[o + 2] = srgb(acc.2 * inv)
        img.pixels[o + 3] = UInt8((acc.3 / Double(ss * ss)).rounded())
    } }
    return img
}
var gradient = RGBAImage(width: 256, height: 256)
for y in 0..<256 { for x in 0..<256 { let o = (y * 256 + x) * 4; gradient.pixels[o] = UInt8(x); gradient.pixels[o + 1] = UInt8(y); gradient.pixels[o + 2] = UInt8((x + y) / 2); gradient.pixels[o + 3] = UInt8(255 - x / 2) } }
func roundTrip(_ img: RGBAImage, _ f: UInt32) -> RGBAImage { TextureCodec.decode(TextureCodec.encode(img, format: f)!, format: f, width: img.width, height: img.height)! }
let gDXT1 = TextureCodec.psnr(gradient, roundTrip(gradient, TextureCodec.dxt1)), gDXT5 = TextureCodec.psnr(gradient, roundTrip(gradient, TextureCodec.dxt5))
let gDXT5a = TextureCodec.psnr(gradient, roundTrip(gradient, TextureCodec.dxt5), channels: [3]), gDXT3a = TextureCodec.psnr(gradient, roundTrip(gradient, TextureCodec.dxt3), channels: [3])
let gBC4 = TextureCodec.psnr(gradient, roundTrip(gradient, TextureCodec.bc4), channels: [0]), gBC5 = TextureCodec.psnr(gradient, roundTrip(gradient, TextureCodec.bc5), channels: [0, 1])
check(gDXT1 > 40 && gDXT5 > 40 && gDXT5a > 45 && gDXT3a > 28 && gBC4 > 45 && gBC5 > 45,
      String(format: "smooth gradient round trip: BC1 %.1f, BC3 %.1f (alpha %.1f), BC2 alpha %.1f (4-bit), BC4 %.1f, BC5 %.1f dB", gDXT1, gDXT5, gDXT5a, gDXT3a, gBC4, gBC5))
func exactRGB(_ f: UInt32) -> Bool {
    let b = roundTrip(gradient, f)
    for p in 0..<(256 * 256) { for c in 0..<3 where b.pixels[p * 4 + c] != gradient.pixels[p * 4 + c] { return false } }
    return true
}
let a8Back = roundTrip(gradient, 28)
let a8Exact = stride(from: 3, to: a8Back.pixels.count, by: 4).allSatisfy { a8Back.pixels[$0] == gradient.pixels[$0] }
check(exactRGB(21) && exactRGB(22) && exactRGB(32) && a8Exact && TextureCodec.encode(gradient, format: 0x20374342) == nil,
      "uncompressed A8R8G8B8 / X8R8G8B8 / A8B8G8R8 / A8 are bit-exact; BC7 is refused (no encoder), never faked")
var cut = gradient
for p in 0..<(256 * 256) { cut.pixels[p * 4 + 3] = (p % 256) < 100 ? 0 : 255 }
let cutBack = roundTrip(cut, TextureCodec.dxt1)
check(cutBack.transparentFraction == cut.transparentFraction, "BC1 punch-through: every transparent texel stays transparent (\(cut.transparentFraction) → \(cutBack.transparentFraction))")

let scene512 = renderScene(512, ss: 4), truth256 = renderScene(256, ss: 8), truth128 = renderScene(128, ss: 8)
let scene512DXT5 = TextureCodec.encode(scene512, format: TextureCodec.dxt5)!
let refit = TextureCodec.decode(BlockResampler.halve(scene512DXT5, width: 512, height: 512, bc3: true), format: TextureCodec.dxt5, width: 256, height: 256)!
let filteredHalf = TextureReencoder.rebuild(top: scene512DXT5, format: TextureCodec.dxt5, width: 512, height: 512, newWidth: 256, newHeight: 256, mips: 1, kind: .color)!
let filteredImg = TextureCodec.decode(filteredHalf.levels[0].data, format: TextureCodec.dxt5, width: 256, height: 256)!
let pRefit = TextureCodec.psnr(truth256, refit, weightByAlpha: true), pFiltered = TextureCodec.psnr(truth256, filteredImg, weightByAlpha: true)
let aRefit = TextureCodec.psnr(truth256, refit, channels: [3]), aFiltered = TextureCodec.psnr(truth256, filteredImg, channels: [3])
check(pFiltered > pRefit + 0.5 && aFiltered >= aRefit,
      String(format: "512 → 256 DXT5 against an area-sampled reference: decode+filter+encode %.2f dB colour / %.2f alpha vs the old block refit %.2f / %.2f", pFiltered, aFiltered, pRefit, aRefit))

print("== Mip chains, alpha coverage, normal maps")
let splatImg: RGBAImage = { var i = RGBAImage(width: 256, height: 256); for y in 0..<256 { for x in 0..<256 {
    let o = (y * 256 + x) * 4, d = hypot(Double(x) - 128, Double(y) - 128) + 10 * sin(Double(x) / 9) * cos(Double(y) / 13)
    i.pixels[o] = 120; i.pixels[o + 1] = 8; i.pixels[o + 2] = 10; i.pixels[o + 3] = d < 70 || (x % 37 < 3 && y % 41 < 3) ? 255 : 0 } }; return i }()
let chainCut = TextureFilter.mipChain(splatImg, levels: 9, kind: .color)
let covTop = TextureFilter.coverage(splatImg), cov32 = TextureFilter.coverage(chainCut[3])
var plainChain = [splatImg]; while plainChain.count < 4 { let q = plainChain.last!; plainChain.append(TextureFilter.resize(q, width: q.width / 2, height: q.height / 2, kind: .color)) }
check(TextureFilter.isCutout(splatImg) && chainCut.count == 9 && chainCut.last!.width == 1 && abs(cov32 - covTop) < 0.02,
      String(format: "cut-out splat: 9 levels to 1×1; alpha-test coverage at 32 px %.3f vs top %.3f (unpreserved filtering: %.3f)", cov32, covTop, TextureFilter.coverage(plainChain[3])))
var normalImg = RGBAImage(width: 128, height: 128)
for y in 0..<128 { for x in 0..<128 {
    let u = (Double(x) - 64) / 40, v = (Double(y) - 64) / 40, r2 = u * u + v * v
    let n = r2 < 1 ? (u, v, (1 - r2).squareRoot()) : (0, 0, 1)
    let o = (y * 128 + x) * 4; normalImg.pixels[o] = UInt8(((n.0 + 1) * 127.5).rounded()); normalImg.pixels[o + 1] = UInt8(((n.1 + 1) * 127.5).rounded()); normalImg.pixels[o + 3] = 255
} }
let normalHalf = TextureFilter.resize(normalImg, width: 64, height: 64, kind: .normal)
let maxLen = (0..<(64 * 64)).map { p -> Double in let x = Double(normalHalf.pixels[p * 4]) / 127.5 - 1, y = Double(normalHalf.pixels[p * 4 + 1]) / 127.5 - 1; return x * x + y * y }.max()!
let centre = (Int(normalHalf.pixels[(32 * 64 + 32) * 4]), Int(normalHalf.pixels[(32 * 64 + 32) * 4 + 1]))
let rim = (0..<(64 * 64)).filter { p in let x = p % 64 - 32, y = p / 64 - 32; return x * x + y * y > 30 * 30 }
check(maxLen <= 1.03 && abs(centre.0 - 129) <= 3 && abs(centre.1 - 129) <= 3 && rim.allSatisfy { abs(Int(normalHalf.pixels[$0 * 4]) - 128) <= 1 },
      String(format: "BC5 normal map: filtered as vectors and renormalised (max x²+y² = %.3f); centre (%d, %d), flat area stays flat", maxLen, centre.0, centre.1))

print("== YTD: textures without mip chains resized by the codec, chains generated")
let noMipYTD = try synthYTD([SynthTex(name: "blood_drip_single", w: 1024, h: 1024, format: 0x35545844, mips: 1, splat: true),
                             SynthTex(name: "smoke_dxt3", w: 512, h: 512, format: 0x33545844, mips: 1),
                             SynthTex(name: "already_mipped", w: 1024, h: 1024, format: 0x31545844, mips: 11)])
let noMipURL = file("nomip.ytd"); try noMipYTD.write(to: noMipURL)
let noMipDoc = try YTDDocument.open(url: noMipURL, data: noMipYTD)
var mipPolicy = TextureReductionPolicy(maxEdge: 256); mipPolicy.resample = true; mipPolicy.rebuildMips = true
let mipRes = try noMipDoc.reduceTextures(policy: mipPolicy)
let mipBack = try YTDDocument.open(url: noMipURL, data: mipRes.data)
func tex(_ d: YTDDocument, _ n: String) -> YTDTexture { d.textures.first { $0.name == n }! }
let dripBefore = TextureCodec.decode(tex(noMipDoc, "blood_drip_single").data, format: TextureCodec.dxt5, width: 1024, height: 1024)!
let dripAfter = TextureCodec.decode(tex(mipBack, "blood_drip_single").data, format: TextureCodec.dxt5, width: 256, height: 256)!
let dripEntry = mipRes.entries.first { $0.name == "blood_drip_single" }!
check(tex(mipBack, "blood_drip_single").width == 256 && tex(mipBack, "blood_drip_single").mipLevels == 7 && dripEntry.quality.contains("dB") && dripEntry.quality.contains("7 mip levels")
      && abs(dripAfter.transparentFraction - dripBefore.transparentFraction) < 0.05,
      "single-mip DXT5 decal 1024 → 256 with a generated 7-level chain (256…4 px): \(dripEntry.quality); transparent area \(String(format: "%.3f → %.3f", dripBefore.transparentFraction, dripAfter.transparentFraction))")
check(tex(mipBack, "smoke_dxt3").width == 256 && tex(mipBack, "smoke_dxt3").format == TextureCodec.dxt3 && tex(mipBack, "already_mipped").mipLevels == 9
      && tex(mipBack, "already_mipped").data == tex(noMipDoc, "already_mipped").data.suffix(tex(mipBack, "already_mipped").data.count),
      "DXT3 without mips is now resized (encoder); a texture with a chain still drops levels byte-identically")
check(mipRes.declaredGraphicsAfter < mipRes.declaredGraphicsBefore && GraphicsBudget.estimatedBytes(mipBack) < GraphicsBudget.estimatedBytes(noMipDoc) / 8,
      "declared graphics memory \(GraphicsBudget.mb(mipRes.declaredGraphicsBefore)) → \(GraphicsBudget.mb(mipRes.declaredGraphicsAfter)), estimated texture memory \(GraphicsBudget.mb(GraphicsBudget.estimatedBytes(noMipDoc))) → \(GraphicsBudget.mb(GraphicsBudget.estimatedBytes(mipBack))) (chains included)")
var oldPolicy = mipPolicy; oldPolicy.filteredResample = false
let oldRes = try noMipDoc.reduceTextures(policy: oldPolicy)
let oldBack = try YTDDocument.open(url: noMipURL, data: oldRes.data)
check(oldRes.entries.first { $0.name == "smoke_dxt3" }?.reduced == false && oldRes.entries.first { $0.name == "blood_drip_single" }?.quality.contains("block refit") == true
      && oldBack.textures.first { $0.name == "blood_drip_single" }?.mipLevels == 1,
      "encoder turned off: the old block refit is used, DXT3 is kept, no chain is generated")
var ddsDXT3 = makeDDS(width: 512, height: 512, mips: 1, fourCC: 0x33545844)
ddsDXT3.replaceSubrange(128..<ddsDXT3.count, with: TextureCodec.encode(renderScene(512, ss: 1), format: TextureCodec.dxt3)!)
let ddsDXT3Red = try DDSTextureReducer.reduce(ddsDXT3, name: "smoke.dds", policy: { var p = TextureReductionPolicy(maxEdge: 256); p.resample = true; return p }())
check(ddsDXT3Red?.newWidth == 256 && DDSTexture.parse(ddsDXT3Red!.data)?.format == 0x33545844, "loose DXT3 DDS without mips: 512 → 256 through the encoder, re-parsed")

print("== Reconstruction (classical: deblock, Lanczos-3, halo-free sharpening; no ML model)")
let scene256DXT = TextureCodec.decode(TextureCodec.encode(truth256, format: TextureCodec.dxt5)!, format: TextureCodec.dxt5, width: 256, height: 256)!
let rec = TextureFilter.reconstruct(scene256DXT, factor: 2, kind: .color, fromBlockCompressed: true)
let lan = TextureFilter.resize(scene256DXT, width: 512, height: 512, kind: .color)
var nearest2 = RGBAImage(width: 512, height: 512)
for y in 0..<512 { for x in 0..<512 { for c in 0..<4 { nearest2.pixels[(y * 512 + x) * 4 + c] = scene256DXT.pixels[((y / 2) * 256 + x / 2) * 4 + c] } } }
let pRec = TextureCodec.psnr(scene512, rec, weightByAlpha: true), pLan = TextureCodec.psnr(scene512, lan, weightByAlpha: true), pNear = TextureCodec.psnr(scene512, nearest2, weightByAlpha: true)
check(pRec > pNear + 1 && pRec >= pLan, String(format: "2× enlargement of a compressed 256 px texture vs the 512 px original: reconstruction %.2f dB, Lanczos alone %.2f, pixel doubling %.2f", pRec, pLan, pNear))
let direct128 = TextureFilter.resize(TextureCodec.decode(scene512DXT5, format: TextureCodec.dxt5, width: 512, height: 512)!, width: 128, height: 128, kind: .color)
let detour128 = TextureFilter.resize(TextureFilter.reconstruct(TextureCodec.decode(scene512DXT5, format: TextureCodec.dxt5, width: 512, height: 512)!, factor: 2, kind: .color, fromBlockCompressed: true), width: 128, height: 128, kind: .color)
let pDirect = TextureCodec.psnr(truth128, direct128, weightByAlpha: true), pDetour = TextureCodec.psnr(truth128, detour128, weightByAlpha: true)
check(abs(pDetour - pDirect) < 1, String(format: "upscale-then-downscale 512 → 1024 → 128: %.2f dB vs direct 512 → 128: %.2f dB — a gain under 1 dB for 4× the work, so the optimiser resizes directly", pDetour, pDirect))
let enl = TextureReconstruction.enlargedDDS(tex(noMipDoc, "already_mipped"), factor: 2)
let enlDDS = enl.flatMap { DDSTexture.parse($0.dds) }
check(enlDDS?.width == 2048 && enlDDS?.mipCount == 10 && enlDDS?.format == 0x31545844 && (enl?.report.bytesAfter ?? 0) > 3 * (enl?.report.bytesBefore ?? .max) / 2 && enl?.report.line.contains("never saves memory") == true,
      "2× reconstructed DDS: \(enl?.report.line ?? "none")")

// MARK: Black Port install workflow — acceptance tests B–F (synthetic files only)
func rscStub(_ version: UInt32, bytes: Int = 4096) -> Data {
    // Flag words carry the version in their top nibbles (as RPF tables copy them).
    var d = Data("RSC7".utf8); var v = version; d.append(Data(bytes: &v, count: 4))
    var sys = UInt32((version >> 4) & 0xF) << 28, gfx = UInt32(version & 0xF) << 28
    d.append(Data(bytes: &sys, count: 4)); d.append(Data(bytes: &gfx, count: 4)); d.append(Data(repeating: 0x5A, count: bytes)); return d
}
func zipMod(_ name: String, _ members: [(String, Data)]) throws -> URL {
    let u = file(name); try? FileManager.default.removeItem(at: u)
    let w = try ZipArchiveWriter(creating: u); for (p, d) in members { try w.add(path: p, data: d) }; _ = try w.finish(); return u
}
let awcBytes = try Data(contentsOf: awcFile)

print("== Acceptance B: sound mod with config dependencies → Black Port package")
let contentXML = """
<?xml version="1.0" encoding="UTF-8"?>
<CDataFileMgr__ContentsOfDataFileXml><dataFiles>
<Item><filename>dlc_myengine:/%PLATFORM%/audio/config/myengine_game.dat</filename><fileType>AUDIO_GAMEDATA</fileType></Item>
<Item><filename>dlc_myengine:/%PLATFORM%/audio/config/myengine_sounds.dat</filename><fileType>AUDIO_SOUNDDATA</fileType></Item>
<Item><filename>dlc_myengine:/%PLATFORM%/audio/config/myengine_amp.dat</filename><fileType>AUDIO_SYNTHDATA</fileType></Item>
<Item><filename>dlc_myengine:/%PLATFORM%/audio/sfx/dlc_myengine</filename><fileType>AUDIO_WAVEPACK</fileType></Item>
</dataFiles></CDataFileMgr__ContentsOfDataFileXml>
"""
let sfxArchive = file("resident_test.rpf")
try RPF7ArchiveWriter.write(files: [RPF7WriteFile(path: "explosions.awc", sourceURL: awcFile)], to: sfxArchive)
let soundZip = try zipMod("EngineSound.zip", [
    ("EngineSound/update/x64/dlcpacks/myengine/setup2.xml", Data("<SSetupData><deviceName>dlc_myengine</deviceName></SSetupData>".utf8)),
    ("EngineSound/update/x64/dlcpacks/myengine/content.xml", Data(contentXML.utf8)),
    ("EngineSound/update/x64/dlcpacks/myengine/x64/audio/config/myengine_game.dat151.rel", Data(repeating: 1, count: 512)),
    ("EngineSound/update/x64/dlcpacks/myengine/x64/audio/config/myengine_sounds.dat54.rel", Data(repeating: 2, count: 512)),
    ("EngineSound/update/x64/dlcpacks/myengine/x64/audio/sfx/dlc_myengine/myengine.awc", awcBytes),
    ("EngineSound/x64/audio/sfx/RESIDENT.rpf", try Data(contentsOf: sfxArchive)),
    ("EngineSound/x64/audio/audio_rel.rpf", try Data(contentsOf: sfxArchive)),
    ("EngineSound/broken.awc", Data("ADAT".utf8) + Data(count: 6)),
    ("EngineSound/readme.txt", Data("Install with OpenIV".utf8)),
])
let soundRep = try BlackPortCompatibilityValidator.validate(soundZip)
func vfor(_ r: BlackPortCompatibilityReport, _ suffix: String) -> BlackPortFileVerdict? { r.files.first { $0.path.lowercased().hasSuffix(suffix.lowercased()) } }
check(soundRep.modFolder == "EngineSound" && soundRep.categories.contains(GTAModCategory.sound.rawValue), "B: mod folder and the sound category detected (\(soundRep.categories))")
check(vfor(soundRep, "content.xml").map { $0.packInner == "content.xml" && $0.destination == "EngineSound/update/x64/dlcpacks/myengine/dlc.rpf" } == true
      && vfor(soundRep, "myengine.awc")?.packInner == "x64/audio/sfx/dlc_myengine/myengine.awc",
      "B: the unpacked add-on pack (setup2.xml) is planned as Mods/EngineSound/update/x64/dlcpacks/myengine/dlc.rpf with its own folder layout inside")
check(soundRep.audio.contains { $0.path.hasSuffix("myengine.awc") && $0.ok } && soundRep.audio.contains { $0.path.hasSuffix("broken.awc") && !$0.ok }
      && soundRep.audio.contains { $0.path.hasSuffix("_game.dat151.rel") && $0.ok },
      "B: AWC containers parsed (valid one passes, a damaged one is reported); game.dat151 has its sounds.dat54 pair")
check(soundRep.audio.contains { !$0.ok && $0.message.contains("myengine_amp.dat") } && soundRep.audio.filter { $0.path.hasSuffix("content.xml") && $0.ok }.count == 3,
      "B: content.xml dependencies: game/sounds data and the wave folder found, the missing amp.dat10 reported")
check(vfor(soundRep, "content.xml")?.status == .unverifiable && vfor(soundRep, "RESIDENT.rpf").map { [.compatible, .afterConversion].contains($0.status) && $0.destination == "EngineSound/x64/audio/sfx/RESIDENT.rpf" } == true
      && vfor(soundRep, "audio_rel.rpf")?.status == .unverifiable && vfor(soundRep, "readme.txt")?.leftOut == true,
      "B: whole audio archive under x64/audio/sfx placed as the port's guide says; audio_rel.rpf 'Cannot be verified'; readme left out")
let soundPkg = try BlackPortPackager.build(soundZip, outputDirectory: tmp.appendingPathComponent("bp-pkg-sound"), report: soundRep)
let soundZipOut = try ZipArchiveReader(url: soundPkg.url)
let packEntry = soundZipOut.entries.first { $0.path == "EngineSound/update/x64/dlcpacks/myengine/dlc.rpf" }
let builtPack = tmp.appendingPathComponent("built-dlc.rpf")
if let packEntry { try soundZipOut.extract(packEntry, to: builtPack) }
let builtList = packEntry == nil ? [] : (try RPF7ArchiveReader(url: builtPack).entries.filter { $0.kind != .directory }.map { $0.path.lowercased() })
check(soundPkg.valid && Set(soundZipOut.entries.filter { !$0.isDirectory }.map(\.path)) == ["EngineSound/update/x64/dlcpacks/myengine/dlc.rpf", "EngineSound/x64/audio/sfx/RESIDENT.rpf", "EngineSound/x64/audio/audio_rel.rpf"],
      "B: package holds the built dlc.rpf and both audio archives, nothing else (\(soundPkg.validationIssues))")
let builtPackProblems = try IOSPortCompatibility.check(builtPack).problems
check(Set(builtList).isSuperset(of: ["content.xml", "setup2.xml", "x64/audio/config/myengine_game.dat151.rel", "x64/audio/sfx/dlc_myengine/myengine.awc"])
      && builtPackProblems.isEmpty && builtPack.le32At(12) == IOSPortRules.openMarker,
      "B: the built dlc.rpf re-reads with every file and the OPEN header the port accepts (\(builtList.count) entries)")

print("== Acceptance C: vehicle mod (models, textures, metadata, dependencies)")
let carTex = try synthYTD([SynthTex(name: "oracle_body", w: 1024, h: 1024, format: 0x35545844, mips: 11)])
let carZip = try zipMod("MyOracle.zip", [
    ("MyOracle/x64e.rpf/levels/gta5/vehicles.rpf/oracle.yft", rscStub(162)),
    ("MyOracle/x64e.rpf/levels/gta5/vehicles.rpf/oracle_hi.yft", rscStub(171)),
    ("MyOracle/x64e.rpf/levels/gta5/vehicles.rpf/oracle.ytd", carTex),
    ("MyOracle/update/update.rpf/common/data/levels/gta5/handling.meta", Data("<CHandlingDataMgr/>".utf8)),
    ("MyOracle/carcols.meta", Data("<CVehicleModelInfoVarGlobal/>".utf8)),
])
let carProfile = try ModIntegrity.profile(carZip, options: UniversalModEngine.Options())
let carEst = BlackPortEstimator.estimate(carProfile, runtime: rtDecoded)
var carRule = PortFileMemoryRule(); carRule.userLimitMB = 1
let carRep = try BlackPortCompatibilityValidator.validate(carZip, estimate: carEst, fileRule: carRule)
check(vfor(carRep, "oracle.yft").map { $0.status == .unverifiable && $0.destination == "MyOracle/x64e.rpf/levels/gta5/vehicles.rpf/oracle.yft" && $0.reasons.joined().contains("file index") } == true,
      "C: a model replacing a file inside vehicles.rpf: game path kept, 'Cannot be verified' until the game's file index confirms it")
check(vfor(carRep, "oracle_hi.yft")?.status == .unsupported && vfor(carRep, "oracle_hi.yft")?.reasons.joined().contains("Enhanced") == true,
      "C: an Enhanced (version 171) model is 'Unsupported by Black Port' with the reason")
check(vfor(carRep, "oracle.ytd")?.status == .afterOptimization && vfor(carRep, "handling.meta").map { $0.status == .compatible && $0.destination == "MyOracle/update/update.rpf/common/data/levels/gta5/handling.meta" && $0.reasons.joined().contains("common/data/levels/gta5/handling.meta") } == true
      && vfor(carRep, "carcols.meta")?.status == .manual,
      "C: texture over the per-file limit → after optimization; handling.meta kept at its update.rpf path (the port's guide accepts it; game path common/data/…); carcols.meta without a location → manual")
check(carRep.overall == .partial && carRep.categories.contains(GTAModCategory.vehicle.rawValue), "C: overall 'Partially compatible' (one model can't load), vehicle category detected")
let carIndex = PortGameIndex.parse("# game file index v1 test\nx64/levels/gta5/vehicles.rpf/oracle.yft\nx64/levels/gta5/vehicles.rpf/oracle.ytd\ncommon/data/carcols.meta\n")
let carRepIdx = try BlackPortCompatibilityValidator.validate(carZip, index: carIndex)
check(vfor(carRepIdx, "oracle.yft")?.status == .compatible && vfor(carRepIdx, "carcols.meta").map { $0.status == .compatible && $0.destination == "MyOracle/common/data/carcols.meta" } == true,
      "C: with the game's file index the replacement is confirmed and carcols.meta is placed at the only game path with that name")
let carPkg = try BlackPortPackager.build(carZip, outputDirectory: tmp.appendingPathComponent("bp-pkg-car"), report: carRep)
let carPkgEntries = try ZipArchiveReader(url: carPkg.url).entries
check(!carPkg.valid && carPkg.validationIssues.contains { $0.contains("oracle.ytd") && $0.contains("Optimise") }
      && !carPkgEntries.contains { $0.path.hasSuffix("oracle_hi.yft") || $0.path.hasSuffix("carcols.meta") },
      "C: a package with a texture still over the limit is not called valid; unsupported and manual files are not packaged")

print("== Acceptance D: nested RPF")
let adderStub = file("adder_stub.yft"); try rscStub(162).write(to: adderStub)
let innerVeh = file("inner_vehicles.rpf"); try RPF7ArchiveWriter.write(files: [RPF7WriteFile(path: "adder.yft", sourceURL: adderStub)], to: innerVeh)
let addonRPF = file("addon_dlc.rpf"); try RPF7ArchiveWriter.write(files: [RPF7WriteFile(path: "x64/levels/gta5/vehicles.rpf", sourceURL: innerVeh), RPF7WriteFile(path: "setup2.xml", sourceURL: soundZip)], to: addonRPF)
var addonBytes = try Data(contentsOf: addonRPF); addonBytes.replaceSubrange(12..<16, with: Data(count: 4))   // NONE marker, as some tools save it
let nestedZip = try zipMod("NestedPack.zip", [
    ("NestedPack/update/x64/dlcpacks/patchday1ng/dlc.rpf/x64/levels/gta5/vehicles.rpf/adder.yft", rscStub(162)),
    ("NestedPack/update/x64/dlcpacks/mycar/dlc.rpf", addonBytes),
])
let nestedRep = try BlackPortCompatibilityValidator.validate(nestedZip)
check(vfor(nestedRep, "adder.yft").map { $0.status == .unsupported && $0.packInner == nil && $0.reasons.joined().contains("archive within an archive") } == true,
      "D: a file in an archive inside the game's own DLC pack (no setup2.xml in the mod) is 'Unsupported by Black Port', not packed as a new pack")
check(vfor(nestedRep, "mycar/dlc.rpf").map { $0.status == .afterConversion && $0.fixHeader } == true, "D: an add-on dlc.rpf saved without encryption → 'Compatible after conversion' (header fix)")
let nestedPkg = try BlackPortPackager.build(nestedZip, outputDirectory: tmp.appendingPathComponent("bp-pkg-nested"), report: nestedRep)
let nz = try ZipArchiveReader(url: nestedPkg.url)
let fixedOut = tmp.appendingPathComponent("fixed-addon.rpf")
if let e = nz.entries.first(where: { $0.path.hasSuffix("mycar/dlc.rpf") }) { try nz.extract(e, to: fixedOut) }
let fixedProblems = try IOSPortCompatibility.check(fixedOut).problems
let fixedSize = (try? Data(contentsOf: fixedOut))?.count ?? -1
check(nestedPkg.valid && fixedOut.le32At(12) == IOSPortRules.openMarker && fixedProblems.isEmpty
      && fixedSize == addonBytes.count && nz.entries.filter { !$0.isDirectory }.count == 1,
      "D: the packaged dlc.rpf has the OPEN header (nested vehicles.rpf walked, nothing the port stops on), same size; the unsupported file stays out")
let nestedOrig = try ZipArchiveReader(url: nestedZip)
let origAddon = try nestedOrig.data(nestedOrig.entries.first { $0.path.hasSuffix("mycar/dlc.rpf") }!)
check(origAddon == addonBytes, "D: the mod's own file is unchanged (the fix went on a copy)")

print("== Acceptance E: export validation catches a damaged package")
var tampered = soundPkg
tampered.validationIssues = []; tampered.validation = []
let wrongHashes = Dictionary(uniqueKeysWithValues: soundPkg.entries.map { ($0.destination, String(repeating: "0", count: 64)) })
try BlackPortPackager.verify(&tampered, hashes: wrongHashes, folder: "EngineSound", work: tmp)
check(!tampered.valid && tampered.validationIssues.count == 3 && tampered.validationIssues.allSatisfy { $0.contains("contents differ") }, "E: a package whose contents don't match what was written is not valid (\(tampered.validationIssues.count) issue(s))")
var wrongFolder = soundPkg; wrongFolder.validationIssues = []
try BlackPortPackager.verify(&wrongFolder, hashes: [:], folder: "Other", work: tmp)
check(wrongFolder.validationIssues.contains { $0.contains("not inside the mod folder") }, "E: files outside the mod's own folder are reported")
let emptyRep = try BlackPortCompatibilityValidator.validate(try zipMod("OnlyDocs.zip", [("OnlyDocs/readme.txt", Data("x".utf8))]))
check(emptyRep.overall == .unverifiable && emptyRep.counted.isEmpty, "E: a download with nothing installable is 'Cannot be verified', never 'Compatible'")

print("== Acceptance F: Black Port usability — structure vs. in-game evidence")
let goodZip = try zipMod("GoodData.zip", [("GoodData/common.rpf/data/ai/vehicleaihandlinginfo.meta", Data("<x/>".utf8))])
let goodRep = try BlackPortCompatibilityValidator.validate(goodZip)
let goodPkg = try BlackPortPackager.build(goodZip, outputDirectory: tmp.appendingPathComponent("bp-pkg-good"), report: goodRep)
check(goodRep.overall == .compatible && goodPkg.valid && vfor(goodRep, "vehicleaihandlinginfo.meta")?.destination == "GoodData/common.rpf/data/ai/vehicleaihandlinginfo.meta",
      "F: a data-file mod is 'Compatible' (structure) and packaged at the port's documented path")
check(goodRep.markdown.contains("Not tested in the game") && !BlackPortStatus.allCases.contains { $0.rawValue.lowercased().contains("tested") || $0.rawValue.lowercased().contains("works") }
      && BlackPortPackager.instructions(goodPkg).contains("GTA V Port › Mods"),
      "F: statuses describe structure only; in-game results are separate (recorded by you); install instructions name the Mods folder without claiming YTD Studio writes there")
let bpOivRep = try BlackPortCompatibilityValidator.validate(bpOIV)
check(bpOivRep.files.first.map { $0.destination == "blood_port_test/blood_port_test.oiv" } == true && bpOivRep.overall == .partial
      && bpOivRep.files.contains { $0.status == .unsupported && $0.path.contains("core_blood.ypt") },
      "F: an .oiv goes into the mod's folder as it is; the operations the port leaves out make it 'Partially compatible'")

print("engine runtime tests: \(passes) passed, \(failures) failed")
exit(failures == 0 ? 0 : 1)

extension URL { func le32At(_ o: Int) -> UInt32? { guard let d = try? Data(contentsOf: self), d.count >= o + 4 else { return nil }; return d.le32Test(o) } }
extension Data { func le32Test(_ o: Int) -> UInt32 { UInt32(self[startIndex + o]) | UInt32(self[startIndex + o + 1]) << 8 | UInt32(self[startIndex + o + 2]) << 16 | UInt32(self[startIndex + o + 3]) << 24 } }
