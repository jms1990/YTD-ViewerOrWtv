import Foundation

// MARK: - Mod functionality preservation and export verification
//
// A mod is not "optimised" because it got smaller: it is optimised when everything the game needs from it is
// still there. Before optimisation a ModFunctionalityProfile records what the mod contains and needs; after
// export the written package is staged again FROM SCRATCH (the same staging the optimiser uses) and a second
// profile is compared against the first:
//   Level 1 file integrity     every file present, non-empty, archives/packages/resources reopen
//   Level 2 structure          texture dictionary entries, names, formats, dimensions/aspect, mips, transparency
//                              and colour (decoded statistics), RPF member lists and entry kinds, untouched files
//                              byte-identical (or, for re-deflated resources, identical once inflated)
//   Level 3 function           OIV operations and their content files, texture names referenced by the mod's
//                              text data (.dat/.meta/.xml/.ini/.txt), the graphics-memory requirement (a mod the
//                              game switches off for memory does nothing), purpose-specific requirements
//   Level 4 export             the profile is built from the exported file itself (reopened and extracted)
//   Level 5 game               not available on this device: always reported as "not verified in game"
// Nothing here modifies files.

enum ModPurpose: String, Codable, CaseIterable {
    case blood = "Blood / gore / decals", vehicle = "Vehicle", weapon = "Weapon", ped = "Ped / character",
         particle = "Particle effects", sound = "Sound", map = "Map / placement", graphics = "Graphics / visual settings",
         script = "Script / plugin", textures = "Textures", unknown = "Unknown"
}

/// Decoded statistics of one mip level: used to prove that transparency and colour survived.
struct TexelStats: Codable, Equatable {
    let width: Int, height: Int
    /// Mean alpha 0…255 (255 for formats without alpha).
    let meanAlpha: Double
    /// Fraction of texels with alpha < 128.
    let transparent: Double
    /// Mean R, G, B over texels with alpha ≥ 128 (colour of the visible part); empty when nothing is visible.
    let meanRGB: [Double]
}

struct TextureRequirement: Codable, Equatable {
    let name: String
    let format: UInt32
    let width: Int, height: Int, mips: Int
    /// Statistics per decoded level width (levels up to 512 px, plus the top level when it is ≤ 2048 px).
    var stats: [Int: TexelStats] = [:]
    var alphaCapable: Bool { TextureFormatInfo.hasAlpha(format) || format == TextureReduction.dxt1 }
}

struct FileRequirement: Codable {
    let path: String
    let category: ModFileCategory
    let bytes: Int64
    let sha256: String
    /// Set when the file could not be opened as what its extension says (the original's own failures are carried).
    var openError: String? = nil
    var textures: [TextureRequirement]? = nil
    var declaredGraphics: Int? = nil
    /// System (virtual) segment the RSC7 header declares: the engine allocates it when the resource loads.
    var declaredSystem: Int? = nil
    /// The resource's page map (root + 8) matches its page flags. nil when not recognised in either layout.
    var pageMapConsistent: Bool? = nil
    /// Inflated resource hash (RSC7), so a lossless re-deflate is accepted as unchanged.
    var inflatedSHA: String? = nil
    /// RPF: member path -> "resource"/"binary"/"encrypted".
    var rpfMembers: [String: String]? = nil
    /// OIV: operation targets and their content sources.
    var oivTargets: [String]? = nil
    var oivMissingSources: Int? = nil
    /// Deep profiles only (ModIntelligence): words of a text data file, printable identifiers inside an RSC7
    /// resource's inflated data, and the resource version. Not used by export verification.
    var tokens: [String]? = nil
    var strings: [String]? = nil
    var rsc7Version: UInt32? = nil
}

struct ModFunctionalityProfile: Codable {
    var purpose: ModPurpose = .unknown
    var purposeEvidence: [String] = []
    var files: [String: FileRequirement] = [:]
    /// Lowercased words found in the mod's text data files (to detect texture names the mod's data refers to).
    var textTokens: Set<String> = []
    var allTextureNames: Set<String> { Set(files.values.flatMap { ($0.textures ?? []).map { $0.name.lowercased() } }) }
    /// Texture names the mod's own text data refers to: these must survive.
    var referencedTextureNames: Set<String> { allTextureNames.intersection(textTokens) }
}

struct IntegrityIssue: Codable, Identifiable {
    var id: String { "\(level)|\(path)|\(message)" }
    let level: Int
    let path: String
    let message: String
    /// Errors make the export fail; warnings are reported.
    let error: Bool
}

struct IntegrityReport: Codable {
    var purpose: ModPurpose = .unknown
    var issues: [IntegrityIssue] = []
    var filesChecked = 0, texturesChecked = 0, referencesChecked = 0
    var levelsPassed: [Int] = []
    var errors: [IntegrityIssue] { issues.filter(\.error) }
    var warnings: [IntegrityIssue] { issues.filter { !$0.error } }
    var passed: Bool { errors.isEmpty }
    /// Paths of files whose optimised version broke a requirement (candidates for restoring the original).
    var failingPaths: Set<String> { Set(errors.map(\.path).filter { !$0.isEmpty }) }
    var summary: String {
        (passed ? "Verified: levels 1–4 passed" : "FAILED: \(errors.count) problem(s)")
            + " — \(filesChecked) file(s), \(texturesChecked) texture(s), \(referencesChecked) data reference(s) checked"
            + (warnings.isEmpty ? "" : ", \(warnings.count) warning(s)") + ". Level 5 (in-game) not verified on this device."
    }
}

enum ModIntegrity {
    static let textExtensions: Set<String> = ["dat", "meta", "xml", "ini", "txt", "cfg", "json", "lua"]

    // MARK: Profile

    /// Profiles `input` (file or folder) using the optimiser's own staging, so paths match its item paths.
    /// `singleFileName`: for a single-file mod (one YTD/RPF…), the name to record it under, so the exported
    /// "<name>_optimized.ytd" is compared with the original "<name>.ytd".
    static func profile(_ input: URL, options: UniversalModEngine.Options, cancel: CancelFlag = CancelFlag(), singleFileName: String? = nil,
                        deep: Bool = false) throws -> ModFunctionalityProfile {
        let work = try StudioFiles.makeWorkDirectory("ModProfile")
        defer { try? FileManager.default.removeItem(at: work) }
        var notes: [String] = []
        var files = try UniversalModEngine.stage(input, work: work, options: options, cancel: cancel, progress: { _ in }, notes: &notes)
        if let name = singleFileName, files.count == 1, files[0].path == input.lastPathComponent {
            files = [UniversalModEngine.StagedFile(path: name, url: files[0].url)]
        }
        var p = ModFunctionalityProfile()
        for f in files { try add(f.path, f.url, depth: 0, into: &p, work: work, options: options, cancel: cancel, deep: deep) }
        classify(&p)
        return p
    }

    private static func add(_ path: String, _ url: URL, depth: Int, into p: inout ModFunctionalityProfile, work: URL,
                            options: UniversalModEngine.Options, cancel: CancelFlag, deep: Bool = false) throws {
        if cancel.isSet { throw ZipError.cancelled }
        let cat = ModFileCategory.classify(path)
        let ext = url.pathExtension.lowercased()
        var r = FileRequirement(path: path, category: cat, bytes: StudioFiles.size(url), sha256: (try? StudioHash.sha256Hex(of: url)) ?? "")
        if r.bytes == 0 { r.openError = "empty file" }
        if cat != .package, cat != .archive, let h = RSC7Header.read(url: url) { r.declaredSystem = h.systemSize; if r.declaredGraphics == nil { r.declaredGraphics = h.graphicsSize } }
        if textExtensions.contains(ext), r.bytes <= 8 << 20, let d = try? Data(contentsOf: url) {
            let text = String(decoding: d, as: UTF8.self).lowercased()
            var words = Set<String>()
            for w in text.split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_") }) where w.count >= 3 && w.count <= 64 { words.insert(String(w)) }
            p.textTokens.formUnion(words)
            if deep { r.tokens = Array(words.sorted().prefix(50_000)) }
        }
        if deep, cat != .package, cat != .archive, let h = RSC7Header.read(url: url) {
            r.rsc7Version = h.version
            if h.virtualSize > 0, h.virtualSize <= StudioMemory.maxInMemoryResourceBytes,
               let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count > 16,
               let inflated = try? YTDDocument.inflateRaw(data.subdata(in: 16..<data.count)) {
                r.strings = ModIntelligence.identifiers(in: inflated)
            }
        }
        switch cat {
        case .textureDictionary, .modelWithTextures:
            if let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
                if RSC7Header.read(data) != nil, data.count > 16, let inflated = try? YTDDocument.inflateRaw(data.subdata(in: 16..<data.count)) {
                    r.inflatedSHA = StudioHash.sha256Hex(inflated)
                }
                if (RSC7Header.read(data)?.virtualSize ?? Int.max) <= StudioMemory.maxInMemoryResourceBytes {
                    do {
                        let doc = try YTDDocument.open(url: url, data: data, allowEmbedded: cat == .modelWithTextures)
                        r.textures = doc.textures.map(requirement)
                        r.declaredGraphics = doc.declaredGraphicsBytes
                        r.pageMapConsistent = doc.pageMapGraphicsCountOffset() != nil
                    } catch { if cat == .textureDictionary { r.openError = error.localizedDescription } }
                }
            } else { r.openError = "unreadable" }
        case .package where depth < UniversalModEngine.maxPackageDepth:
            do {
                let zip = try ZipArchiveReader(url: url)
                guard zip.entries.reduce(UInt64(0), { $0 + $1.uncompressedSize }) <= options.maxExpandedBytes else { throw YTDError("expands beyond the safety limit") }
                if ext == "oiv" {
                    let (pkg, _) = try OIVPackage.open(url)
                    r.oivTargets = pkg.operations.map { $0.target.lowercased() }
                    r.oivMissingSources = pkg.missingSources().count
                }
                let dir = work.appendingPathComponent("p-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: dir) }
                for e in zip.entries where !e.isDirectory && StudioFiles.isSafeRelativePath(e.path) {
                    let u = dir.appendingPathComponent(e.path)
                    try zip.extract(e, to: u, cancel: cancel)
                    try add(path + "/" + e.path, u, depth: depth + 1, into: &p, work: work, options: options, cancel: cancel, deep: deep)
                    try? FileManager.default.removeItem(at: u)
                }
            } catch ZipError.cancelled { throw ZipError.cancelled }
            catch { r.openError = "package does not reopen: \(error.localizedDescription)" }
        case .archive where ext == "rpf":
            do {
                let ed = try RPF7ArchiveEditor(url: url, workDirectory: work.appendingPathComponent("rpf-\(UUID().uuidString)"), allowSwappedMagic: options.allowSwappedMagic)
                defer { ed.cleanup() }
                var members: [String: String] = [:]
                for n in ed.walk() where n.kind != .directory {
                    members[n.path.lowercased()] = n.encrypted != 0 ? "encrypted" : (n.kind == .resource ? "resource" : "binary")
                    guard n.encrypted == 0, depth < UniversalModEngine.maxPackageDepth else { continue }
                    let u = work.appendingPathComponent("m-\(UUID().uuidString)-\(n.name)")
                    try ed.extract(n, to: u)
                    try add(path + "/" + n.path, u, depth: depth + 1, into: &p, work: work, options: options, cancel: cancel, deep: deep)
                    try? FileManager.default.removeItem(at: u)
                }
                r.rpfMembers = members
            } catch ZipError.cancelled { throw ZipError.cancelled }
            catch { r.openError = "archive does not reopen: \(error.localizedDescription)" }
        default: break
        }
        p.files[path] = r
    }

    static func requirement(_ t: YTDTexture) -> TextureRequirement {
        var req = TextureRequirement(name: t.name, format: t.format, width: t.width, height: t.height, mips: t.mipLevels)
        var offset = 0, w = t.width, h = t.height
        for level in 0..<max(1, t.mipLevels) {
            guard let size = TextureFormatInfo.levelBytes(format: t.format, width: w, height: h), offset + size <= t.data.count else { break }
            if (w <= 512 && h <= 512) || (level == 0 && w * h <= 2048 * 2048),
               let s = TexelDecoder.stats(t.data.subdata(in: offset..<(offset + size)), format: t.format, width: w, height: h) {
                req.stats[w] = s
            }
            offset += size; w = max(1, w / 2); h = max(1, h / 2)
            if w < 4 || h < 4 { break }
        }
        return req
    }

    static func classify(_ p: inout ModFunctionalityProfile) {
        var votes: [ModPurpose: Int] = [:]
        var evidence: [String] = []
        for f in p.files.values {
            let lower = f.path.lowercased(), ext = (lower as NSString).pathExtension
            var v: ModPurpose? = nil
            switch ext {
            case "ypt": v = .particle
            case "awc", "rel": v = .sound
            case "ymap", "ytyp": v = .map
            case "asi", "dll", "lua", "cs": v = .script
            default:
                if lower.contains("timecycle") || lower.contains("visualsettings") || lower.hasSuffix("visualsettings.dat") { v = .graphics }
                else if [.textureDictionary, .modelWithTextures].contains(f.category) || ext == "dds" {
                    switch TextureUseCategory.classify(f.path) {
                    case .bloodDecal: v = .blood
                    case .vehicle: v = .vehicle
                    case .weapon: v = .weapon
                    case .ped: v = .ped
                    case .environment: v = .map
                    case .effects: v = .particle
                    case .other: v = .textures
                    }
                } else if lower.contains("blood") || lower.contains("decal") || lower.contains("vfx") { v = .blood }
            }
            if let v { votes[v, default: 0] += 1; if evidence.count < 12 { evidence.append("\(f.path) → \(v.rawValue)") } }
        }
        p.purpose = votes.max { $0.value < $1.value }?.key ?? .unknown
        if votes[.blood, default: 0] > 0 { p.purpose = .blood }   // any blood/decal content defines a blood mod's requirements
        p.purposeEvidence = evidence
    }

    // MARK: Verification

    static func verify(original o: ModFunctionalityProfile, exported e: ModFunctionalityProfile, budget: GraphicsBudget) -> IntegrityReport {
        var rep = IntegrityReport(purpose: o.purpose)
        func issue(_ level: Int, _ path: String, _ msg: String, error: Bool = true) { rep.issues.append(IntegrityIssue(level: level, path: path, message: msg, error: error)) }

        // Level 1 — every file present, non-empty, reopens if the original did.
        for (path, of) in o.files.sorted(by: { $0.key < $1.key }) {
            rep.filesChecked += 1
            guard let ef = e.files[path] else { issue(1, path, "missing from the exported mod"); continue }
            if ef.bytes == 0 && of.bytes > 0 { issue(1, path, "exported file is empty") }
            if let err = ef.openError, of.openError == nil { issue(1, path, "no longer opens: \(err)") }
        }
        for path in e.files.keys where o.files[path] == nil { issue(1, path, "unexpected new file in the export", error: false) }

        // Level 2 — structure.
        for (path, of) in o.files.sorted(by: { $0.key < $1.key }) {
            guard let ef = e.files[path] else { continue }
            if let om = of.rpfMembers {
                let em = ef.rpfMembers ?? [:]
                let missing = Set(om.keys).subtracting(em.keys)
                if !missing.isEmpty { issue(2, path, "RPF lost \(missing.count) entr(ies): \(missing.sorted().prefix(4).joined(separator: ", "))") }
                for (k, v) in om where em[k] != nil && em[k] != v { issue(2, path, "RPF entry \(k) changed type (\(v) → \(em[k]!))") }
            }
            if of.pageMapConsistent == true && ef.pageMapConsistent != true {
                issue(2, path, "the resource's page map no longer matches its page flags (the game could refuse to load it)")
            }
            if let ot = of.textures {
                guard let et = ef.textures else { issue(2, path, "texture dictionary no longer parses"); continue }
                var byName: [String: TextureRequirement] = [:]
                for t in et where byName[t.name.lowercased()] == nil { byName[t.name.lowercased()] = t }
                if et.count != ot.count { issue(2, path, "texture count changed \(ot.count) → \(et.count)") }
                for t in ot {
                    rep.texturesChecked += 1
                    guard let n = byName[t.name.lowercased()] else { issue(2, path, "texture \(t.name) is missing (references to it would fail)"); continue }
                    for m in compareTexture(t, n) { issue(2, path, "\(t.name): \(m)") }
                }
            } else if of.sha256 != ef.sha256 && of.rpfMembers == nil && of.oivTargets == nil && of.category != .package && of.category != .archive {
                // Not a texture container: must be untouched (or losslessly re-deflated).
                let image = ["dds", "png", "jpg", "jpeg"].contains((path as NSString).pathExtension.lowercased())
                if let a = of.inflatedSHA, a == ef.inflatedSHA { /* identical resource contents */ }
                else if !image { issue(2, path, "contents changed, but only textures may be changed") }
            }
        }

        // Level 3 — function.
        for (path, of) in o.files where of.oivTargets != nil {
            guard let ef = e.files[path] else { continue }
            if ef.oivTargets != of.oivTargets { issue(3, path, "OIV install operations changed") }
            if (ef.oivMissingSources ?? 0) > (of.oivMissingSources ?? 0) { issue(3, path, "OIV now refers to content files that are missing") }
        }
        let exportedNames = e.allTextureNames
        for name in o.referencedTextureNames.sorted() {
            rep.referencesChecked += 1
            if !exportedNames.contains(name) {
                let owner = o.files.values.first { f in (f.textures ?? []).contains { $0.name.lowercased() == name } }?.path ?? ""
                issue(3, owner, "texture \(name), referenced by the mod's data files, is gone")
            }
        }
        if let limit = budget.perFileBytes {
            for (path, ef) in e.files {
                if let d = ef.declaredGraphics, ef.category == .textureDictionary, d > limit, let od = o.files[path]?.declaredGraphics {
                    issue(3, path, "still declares \(GraphicsBudget.mb(d)) of graphics memory (budget \(GraphicsBudget.mb(limit)))"
                          + (d < od ? "; reduced from \(GraphicsBudget.mb(od))" : "") + " — the game may switch this file off", error: false)
                }
            }
        }
        if o.purpose == .blood {
            let decals = o.files.values.flatMap { f in (f.textures ?? []).filter { $0.alphaCapable }.map { (f.path, $0) } }
            if decals.isEmpty { issue(3, "", "blood mod without any transparent texture: nothing to verify for decal transparency", error: false) }
        }

        rep.levelsPassed = [1, 2, 3, 4].filter { l in !rep.errors.contains { $0.level == l } }
        return rep
    }

    /// Problems with an optimised texture compared with its original requirement.
    static func compareTexture(_ o: TextureRequirement, _ n: TextureRequirement) -> [String] {
        var out: [String] = []
        let convertedToDXT1 = o.format == TextureReduction.dxt5 && n.format == TextureReduction.dxt1
        if n.format != o.format && !convertedToDXT1 { out.append("format changed \(TextureFormatInfo.name(o.format)) → \(TextureFormatInfo.name(n.format))") }
        if n.width > o.width || n.height > o.height { out.append("grew \(o.width)×\(o.height) → \(n.width)×\(n.height)") }
        if n.width * o.height != n.height * o.width { out.append("aspect ratio changed \(o.width)×\(o.height) → \(n.width)×\(n.height)") }
        if n.mips < 1 { out.append("no mip levels") }
        if o.mips >= 4 && n.mips == 1 && max(n.width, n.height) > 64 { out.append("mip chain removed (\(o.mips) → 1); distant decals would shimmer or vanish") }
        // Decoded comparison: same width level when both have it (exact for mip drop / opaque DXT1), else nearest.
        if let w = Set(o.stats.keys).intersection(n.stats.keys).max(), let a = o.stats[w], let b = n.stats[w] {
            out += compareStats(a, b, exact: true)
        } else if let b = n.stats.max(by: { $0.key < $1.key })?.value,
                  let a = o.stats.filter({ $0.key >= b.width }).min(by: { $0.key < $1.key })?.value ?? o.stats.max(by: { $0.key < $1.key })?.value {
            out += compareStats(a, b, exact: false)
        } else if !o.stats.isEmpty && n.stats.isEmpty {
            out.append("pixels can no longer be decoded")
        }
        return out
    }

    static func compareStats(_ a: TexelStats, _ b: TexelStats, exact: Bool) -> [String] {
        var out: [String] = []
        let alphaTol = exact ? 1.0 : 20.0, fracTol = exact ? 0.01 : 0.10, rgbTol = exact ? 2.0 : 24.0
        if abs(a.meanAlpha - b.meanAlpha) > alphaTol { out.append(String(format: "transparency changed (mean alpha %.0f → %.0f)", a.meanAlpha, b.meanAlpha)) }
        if abs(a.transparent - b.transparent) > fracTol { out.append(String(format: "transparent area changed %.0f%% → %.0f%%", a.transparent * 100, b.transparent * 100)) }
        if a.transparent < 0.999 && b.transparent >= 0.999 { out.append("texture became fully transparent (decal would be invisible)") }
        if a.meanRGB.count == 3, b.meanRGB.count == 3, zip(a.meanRGB, b.meanRGB).contains(where: { abs($0 - $1) > rgbTol }) {
            out.append(String(format: "colour changed (RGB %.0f,%.0f,%.0f → %.0f,%.0f,%.0f)", a.meanRGB[0], a.meanRGB[1], a.meanRGB[2], b.meanRGB[0], b.meanRGB[1], b.meanRGB[2]))
        }
        return out
    }
}

/// Decodes one level of the formats whose layout is public (BC1/BC2/BC3, BC4, uncompressed 8/16/32-bit) into
/// statistics. Returns nil for formats it cannot decode (BC5 two-channel data has no alpha/colour meaning, BC7).
enum TexelDecoder {
    static func stats(_ data: Data, format: UInt32, width: Int, height: Int) -> TexelStats? {
        var sumA = 0.0, transparent = 0, visible = 0
        var sum = [0.0, 0.0, 0.0]
        func add(_ r: Int, _ g: Int, _ b: Int, _ a: Int) {
            sumA += Double(a)
            if a < 128 { transparent += 1 } else { visible += 1; sum[0] += Double(r); sum[1] += Double(g); sum[2] += Double(b) }
        }
        let bytes = [UInt8](data)
        let count = width * height
        switch format {
        case 0x31545844, 0x33545844, 0x35545844:
            let blockBytes = format == 0x31545844 ? 8 : 16
            let bw = (width + 3) / 4, bh = (height + 3) / 4
            guard bytes.count >= bw * bh * blockBytes else { return nil }
            func rgb(_ c: Int) -> (Int, Int, Int) { ((c >> 11) * 255 / 31, ((c >> 5) & 63) * 255 / 63, (c & 31) * 255 / 31) }
            for by in 0..<bh {
                for bx in 0..<bw {
                    let p = (by * bw + bx) * blockBytes, c = p + blockBytes - 8
                    let c0 = Int(bytes[c]) | Int(bytes[c + 1]) << 8, c1 = Int(bytes[c + 2]) | Int(bytes[c + 3]) << 8
                    let a = rgb(c0), b = rgb(c1)
                    let four = format != 0x31545844 || c0 > c1
                    var pal: [(Int, Int, Int, Int)] = [(a.0, a.1, a.2, 255), (b.0, b.1, b.2, 255)]
                    if four {
                        pal.append(((2 * a.0 + b.0) / 3, (2 * a.1 + b.1) / 3, (2 * a.2 + b.2) / 3, 255))
                        pal.append(((a.0 + 2 * b.0) / 3, (a.1 + 2 * b.1) / 3, (a.2 + 2 * b.2) / 3, 255))
                    } else {
                        pal.append(((a.0 + b.0) / 2, (a.1 + b.1) / 2, (a.2 + b.2) / 2, 255)); pal.append((0, 0, 0, 0))
                    }
                    let idx = Int(bytes[c + 4]) | Int(bytes[c + 5]) << 8 | Int(bytes[c + 6]) << 16 | Int(bytes[c + 7]) << 24
                    var alpha = [Int](repeating: -1, count: 16)
                    if format == 0x35545844 {
                        let a0 = Int(bytes[p]), a1 = Int(bytes[p + 1])
                        var table = [a0, a1]
                        if a0 > a1 { for k in 1...6 { table.append(((7 - k) * a0 + k * a1) / 7) } }
                        else { for k in 1...4 { table.append(((5 - k) * a0 + k * a1) / 5) }; table += [0, 255] }
                        var bits: UInt64 = 0
                        for i in 0..<6 { bits |= UInt64(bytes[p + 2 + i]) << UInt64(8 * i) }
                        for i in 0..<16 { alpha[i] = table[Int((bits >> UInt64(3 * i)) & 7)] }
                    } else if format == 0x33545844 {
                        for i in 0..<16 { alpha[i] = Int((bytes[p + i / 2] >> UInt8(4 * (i % 2))) & 0xF) * 17 }
                    }
                    for i in 0..<16 where bx * 4 + i % 4 < width && by * 4 + i / 4 < height {
                        let v = pal[(idx >> (2 * i)) & 3]
                        add(v.0, v.1, v.2, alpha[i] >= 0 ? alpha[i] : v.3)
                    }
                }
            }
        case 0x31495441:   // BC4: one channel, reported as alpha-less grey
            let bw = (width + 3) / 4, bh = (height + 3) / 4
            guard bytes.count >= bw * bh * 8 else { return nil }
            for blk in 0..<(bw * bh) {
                let p = blk * 8, a0 = Int(bytes[p]), a1 = Int(bytes[p + 1])
                var table = [a0, a1]
                if a0 > a1 { for k in 1...6 { table.append(((7 - k) * a0 + k * a1) / 7) } } else { for k in 1...4 { table.append(((5 - k) * a0 + k * a1) / 5) }; table += [0, 255] }
                var bits: UInt64 = 0
                for i in 0..<6 { bits |= UInt64(bytes[p + 2 + i]) << UInt64(8 * i) }
                for i in 0..<16 { let v = table[Int((bits >> UInt64(3 * i)) & 7)]; add(v, v, v, 255) }
            }
        case 21, 32, 22:
            guard bytes.count >= count * 4 else { return nil }
            for i in 0..<count {
                let o = i * 4
                let a = format == 22 ? 255 : Int(bytes[o + 3])
                if format == 32 { add(Int(bytes[o]), Int(bytes[o + 1]), Int(bytes[o + 2]), a) }   // A8B8G8R8: R first in memory
                else { add(Int(bytes[o + 2]), Int(bytes[o + 1]), Int(bytes[o]), a) }             // A8R8G8B8: B first
            }
        case 28:
            guard bytes.count >= count else { return nil }
            for i in 0..<count { add(0, 0, 0, Int(bytes[i])) }
        case 50:
            guard bytes.count >= count else { return nil }
            for i in 0..<count { let v = Int(bytes[i]); add(v, v, v, 255) }
        case 51:
            guard bytes.count >= count * 2 else { return nil }
            for i in 0..<count { let v = Int(bytes[i * 2]); add(v, v, v, Int(bytes[i * 2 + 1])) }
        default:
            return nil
        }
        let n = Double(transparent + visible)
        guard n > 0 else { return nil }
        return TexelStats(width: width, height: height, meanAlpha: sumA / n, transparent: Double(transparent) / n,
                          meanRGB: visible > 0 ? sum.map { $0 / Double(visible) } : [])
    }
}
