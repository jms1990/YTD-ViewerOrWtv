import Foundation

// MARK: - GTA mod intelligence: what a mod changes, what depends on what, what conflicts, what is wrong
//
// Everything here is STATIC analysis of the files themselves. Nothing is executed, nothing is modified, and
// nothing is claimed about how the game behaves at runtime. Evidence rules:
//   * A dependency is recorded only when a name is literally present in both places: a word in a text data
//     file (.dat/.meta/.xml…) or an identifier string inside an inflated RSC7 resource equals the name of a
//     texture in one of the mod's texture dictionaries, or an identifier inside one of its particle (.ypt)
//     resources. Binary layouts that are not publicly documented are never parsed for meaning.
//   * Names that cannot be resolved inside the mod are reported as information, never as errors: GTA V mods
//     routinely refer to the game's own (vanilla) assets, which are not part of the download.
//   * A conflict is two mods that both ship a file for the same game file name with different contents.
//   * Repairs are limited to operations whose result this app can verify (UniversalModEngine + ModIntegrity).

/// The twenty mod categories the studio recognises, each with the rule the engine actually applies.
enum GTAModCategory: String, CaseIterable, Codable, Identifiable {
    case bloodGore = "Blood & gore", graphics = "Graphics & visual enhancement", texturePack = "Texture pack",
         vehicle = "Vehicle", ped = "Character / ped", weapon = "Weapon", clothing = "Clothing", map = "Map",
         environment = "Environment", weather = "Weather", lighting = "Lighting", particle = "Particle effects",
         explosion = "Explosion effects", fire = "Fire effects", water = "Water effects", animation = "Animation",
         sound = "Sound", collision = "Collision", model = "Model replacement", ui = "UI / HUD"
    var id: String { rawValue }

    /// What the optimiser does with files of this category. Every sentence describes implemented behaviour.
    var rule: String {
        switch self {
        case .bloodGore, .particle, .explosion, .fire:
            return "Decal and particle textures may be reduced (mip drop or block resample). Transparency, names, formats and mip presence are verified after export; particle definitions (.ypt structure) and effect data files are kept byte-identical."
        case .graphics, .weather, .lighting, .water, .environment:
            return "Settings files (timecycle, visualsettings, weather .xml/.meta/.dat) are never changed. Only texture dictionaries are reduced, within the limits you set."
        case .texturePack:
            return "Texture dictionaries are reduced to the size or memory budget you choose; the declared graphics memory is rebuilt from the page layout and verified."
        case .vehicle, .weapon, .ped, .clothing, .model:
            return "Embedded textures in YDR/YDD/YFT may be reduced in place; vertex/index buffers, skeletons and shaders are not touched. External YTDs are reduced like any texture dictionary."
        case .map:
            return "YMAP/YTYP placement and archetype data are inspected (RSC7 header, sizes) and kept byte-for-byte; only their textures may change."
        case .animation:
            return "YCD animation dictionaries are inspected and preserved byte-for-byte (lossless re-deflate at most)."
        case .sound:
            return "AWC/REL audio is analysed and kept byte-for-byte; audio is never re-encoded."
        case .collision:
            return "YBN collision and YNV navigation are never modified (lossless re-deflate at most, verified identical when inflated)."
        case .ui:
            return "HUD/frontend texture dictionaries are reduced only within your limits; scaleform (.gfx) files are preserved."
        }
    }

    /// Categories of one file, from its path and extension (names only, never contents).
    static func classify(_ path: String) -> Set<GTAModCategory> {
        let p = path.lowercased().replacingOccurrences(of: "\\", with: "/")
        let ext = (p as NSString).pathExtension
        let name = (p as NSString).lastPathComponent
        func any(_ k: [String]) -> Bool { k.contains { p.contains($0) } }
        var c = Set<GTAModCategory>()
        if any(["blood", "gore", "wound", "fxdecal", "splat", "bullet_hole", "bullethole"]) { c.insert(.bloodGore) }
        if ext == "ypt" || any(["ptfx", "particle"]) { c.insert(.particle) }
        if any(["explosion", "explo"]) { c.insert(.explosion) }
        if any(["fire", "flame"]) && !any(["firearm"]) { c.insert(.fire) }
        if any(["water", "ocean", "wave"]) { c.insert(.water) }
        if any(["timecycle", "visualsettings", "postfx", "graphics", "shader", ".fxc"]) { c.insert(.graphics) }
        if any(["weather", "w_rain", "clouds", "sky"]) { c.insert(.weather) }
        if any(["light", "corona", "lodlights", "distantlights"]) { c.insert(.lighting) }
        if ext == "ycd" || any(["anim", "clip_"]) { c.insert(.animation) }
        if ["awc", "rel", "wav", "ogg", "mp3"].contains(ext) || any(["/audio/", "sfx", "sound"]) { c.insert(.sound) }
        if ["ybn", "ynv", "ynd"].contains(ext) { c.insert(.collision) }
        if ["ymap", "ytyp"].contains(ext) || any(["/maps/", "levels/gta5"]) { c.insert(.map) }
        if any(["terrain", "/props/", "foliage", "tree", "grass", "hills", "country"]) { c.insert(.environment) }
        if any(["hud", "frontend", "minimap", "radar", "scaleform", ".gfx", "fonts"]) { c.insert(.ui) }
        if any(["/vehicles", "vehicles.rpf", "vehshare", "vehicle", "/cars/", "/bikes/"]) { c.insert(.vehicle) }
        if name.hasPrefix("w_") || any(["/weapons", "weapon"]) { c.insert(.weapon) }
        if any(["streamedpeds", "componentpeds", "/peds/", "peds.rpf", "player_zero", "player_one", "player_two", "mp_m_", "mp_f_"])
            || ["a_m_", "a_f_", "s_m_", "s_f_", "u_m_", "ig_"].contains(where: { name.hasPrefix($0) }) { c.insert(.ped) }
        if ["jbib", "lowr", "feet", "teef", "accs", "hand", "uppr", "decl", "berd", "hair", "task", "p_head", "p_eyes"].contains(where: { name.contains($0 + "_") }) { c.insert(.clothing) }
        if ["ydr", "ydd", "yft"].contains(ext) { c.insert(.model) }
        if ext == "ytd" && c.isEmpty { c.insert(.texturePack) }
        return c
    }
}

/// What YTD Studio can do with each format. Every capability listed is implemented and covered by the regression
/// suite; anything not listed is not done. "Confirmed in Black Port" is never claimed: nothing was tested in the game.
enum FormatCapability: String, CaseIterable, Codable {
    case read = "Read", inspect = "Inspect", modify = "Modify", optimize = "Optimise", rebuild = "Rebuild",
         validate = "Validate", install = "Install", export = "Export"
}

struct FormatSupport: Identifiable {
    var id: String { ext }
    let ext: String, name: String, inspect: String, optimise: String
    var capabilities: Set<FormatCapability> = [.read, .inspect, .export]
    /// Always false: YTD Studio has no way to run Black Port; compatibility is estimated, never confirmed.
    let confirmedInBlackPort = false

    static let resourceCaps: Set<FormatCapability> = [.read, .inspect, .validate, .export]
    static let table: [FormatSupport] = [
        .init(ext: "ytd", name: "Texture dictionary", inspect: "Every texture: name, format, size, mips, decoded preview and alpha statistics; page flags and page map.",
              optimise: "Mip drop, block resample of single-mip DXT1/DXT5/BC4/BC5/uncompressed, opaque DXT5→DXT1, graphics pages rebuilt so the declared memory drops; verified after export.",
              capabilities: Set(FormatCapability.allCases)),
        .init(ext: "ydr", name: "Drawable", inspect: "RSC7 header, sizes, embedded texture dictionary, identifier strings (texture/shader names).",
              optimise: "Embedded textures reduced in place; geometry, skeleton and shaders never changed.", capabilities: Set(FormatCapability.allCases)),
        .init(ext: "ydd", name: "Drawable dictionary", inspect: "As drawable.", optimise: "As drawable.", capabilities: Set(FormatCapability.allCases)),
        .init(ext: "yft", name: "Fragment", inspect: "As drawable.", optimise: "Embedded textures only; physics/fragment data never changed.", capabilities: Set(FormatCapability.allCases)),
        .init(ext: "ypt", name: "Particle effects", inspect: "Embedded texture dictionary and identifier strings (effect and texture names) used for dependency checks.",
              optimise: "Embedded particle textures reduced in place; effect rules unchanged.", capabilities: Set(FormatCapability.allCases)),
        .init(ext: "ymap", name: "Map placement", inspect: "RSC7 header and sizes, identifier strings.", optimise: "Preserved byte-for-byte (lossless re-deflate at most). Placements are never edited.",
              capabilities: resourceCaps.union([.optimize, .install])),
        .init(ext: "ybn", name: "Collision", inspect: "RSC7 header and sizes.", optimise: "Never modified (lossless re-deflate at most).", capabilities: resourceCaps.union([.optimize, .install])),
        .init(ext: "ytyp", name: "Archetypes", inspect: "RSC7 header and sizes, identifier strings.", optimise: "Preserved byte-for-byte (lossless re-deflate at most).", capabilities: resourceCaps.union([.optimize, .install])),
        .init(ext: "ycd", name: "Animation dictionary", inspect: "RSC7 header and sizes.", optimise: "Preserved byte-for-byte (lossless re-deflate at most).", capabilities: resourceCaps.union([.optimize, .install])),
        .init(ext: "ynv", name: "Navigation mesh", inspect: "RSC7 header and sizes.", optimise: "Never modified (lossless re-deflate at most).", capabilities: resourceCaps.union([.optimize, .install])),
        .init(ext: "ynd", name: "Path nodes", inspect: "RSC7 header and sizes.", optimise: "Never modified (lossless re-deflate at most).", capabilities: resourceCaps.union([.optimize, .install])),
        .init(ext: "yld", name: "Cloth", inspect: "RSC7 header and sizes.", optimise: "Never modified (lossless re-deflate at most).", capabilities: resourceCaps.union([.optimize, .install])),
        .init(ext: "awc", name: "Audio wave container", inspect: "Streams, codec (PCM / GTA ADPCM), sample rate, samples, duration, chunk table, decoded PCM size; encrypted and multichannel containers identified.",
              optimise: "Unencrypted PC single-channel streams: PCM → GTA ADPCM and/or a lower sample rate with every timing field kept; rebuilt, re-opened and decoded before use. Encrypted / multichannel / console containers preserved.",
              capabilities: Set(FormatCapability.allCases)),
        .init(ext: "rel", name: "Audio sound definitions (dat54/dat151…)", inspect: "Type and length fields only; references are hashed and not resolved.",
              optimise: "Never modified: preserved byte-for-byte.", capabilities: [.read, .inspect, .install, .export]),
        .init(ext: "wav", name: "PCM WAV", inspect: "Codec, channels, rate, bit depth, duration.",
              optimise: "Lower sample rate and/or 24/32-bit/float → 16-bit; channels and duration kept; re-read before use.", capabilities: Set(FormatCapability.allCases)),
        .init(ext: "ogg", name: "Ogg Vorbis / Opus", inspect: "Codec, channels, rate, duration.", optimise: "Not re-encoded (no encoder included): preserved.", capabilities: [.read, .inspect, .install, .export]),
        .init(ext: "mp3", name: "MP3", inspect: "First-frame header: rate, bitrate, channels.", optimise: "Not re-encoded (no encoder included): preserved.", capabilities: [.read, .inspect, .install, .export]),
        .init(ext: "dds", name: "DirectDraw Surface", inspect: "Header, format, size, mips.", optimise: "Mip drop and block resample as for YTD textures.", capabilities: Set(FormatCapability.allCases)),
        .init(ext: "xml / meta / dat", name: "Configuration (handling, weapons, vehicles…)", inspect: "Parsed for well-formedness and for texture / effect / model names used in dependency checks.",
              optimise: "Never rewritten.", capabilities: [.read, .inspect, .validate, .install, .export]),
        .init(ext: "asi / dll", name: "Script plugins", inspect: "PE header, architecture, imports (static analysis; never executed).", optimise: "Never rewritten.", capabilities: [.read, .inspect, .install, .export]),
        .init(ext: "rpf", name: "RPF7 archive", inspect: "Unencrypted (OPEN/NONE) directory tree, member kinds, nested archives. AES/NG-encrypted members are listed but not read.",
              optimise: "Members optimised (textures, audio, lossless resources) and the archive rewritten as RPF7 OPEN with the same paths; encrypted members are kept as they are.",
              capabilities: Set(FormatCapability.allCases)),
        .init(ext: "oiv", name: "OpenIV package", inspect: "assembly.xml metadata, operations, targets and content sources (scripts are never executed).",
              optimise: "content/ files optimised, package rebuilt with the same assembly and paths; missing sources reported. Installed on the iPhone into a game folder copy (supported operations) without any PC tool.",
              capabilities: Set(FormatCapability.allCases)),
        .init(ext: "zip", name: "ZIP download", inspect: "Members, nested packages and archives.", optimise: "Members optimised, rebuilt with the same layout.", capabilities: Set(FormatCapability.allCases).subtracting([.install]))
    ]
}

enum DiagnosticSeverity: Int, Codable, Comparable {
    case info = 0, warning = 1, error = 2
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    var label: String { ["Info", "Warning", "Error"][rawValue] }
}

/// A repair this app can perform and verify. Each writes a NEW file; the original is never modified.
enum RepairAction: String, Codable {
    /// Rebuild graphics page flags/page map to the texture data that is present (pixels unchanged).
    case losslessRepack = "Rebuild page layout (lossless)"
    /// Reduce textures until each dictionary fits the graphics-memory budget (verified after export).
    case fitToBudget = "Fit to the graphics-memory budget"
}

struct ModDiagnostic: Identifiable, Codable {
    var id: String { code + "|" + asset + "|" + mod }
    let severity: DiagnosticSeverity
    let code: String
    let mod: String
    let asset: String
    /// 1. what is wrong
    let what: String
    /// 2. why it matters
    let why: String
    /// 4. what this app can do about it automatically (nil = nothing)
    var repair: RepairAction? = nil
    /// 5. what needs the user
    var manual: String? = nil
}

struct DependencyEdge: Identifiable, Codable, Hashable {
    enum Kind: String, Codable { case dataTexture = "data → texture", dataEffect = "data → particle effect",
                                    resourceTexture = "resource → texture", installs = "OIV installs" }
    var id: String { "\(kind.rawValue)|\(from)|\(to)|\(name)" }
    let kind: Kind
    let from: String
    let to: String
    let name: String
}

struct BloodFXCheck: Identifiable, Codable {
    enum Status: String, Codable { case pass = "Pass", warning = "Warning", fail = "Fail", notApplicable = "Not applicable" }
    var id: String { name }
    let name: String
    let status: Status
    let detail: String
}

struct ModConflict: Identifiable, Codable {
    var id: String { gameFile }
    let gameFile: String
    /// (mod, path inside it)
    let sources: [String]
    let bloodChain: Bool
}

struct ModIntelligenceReport {
    var mods: [String] = []
    var fileCount = 0, textureCount = 0
    var categories: [GTAModCategory: Int] = [:]
    var edges: [DependencyEdge] = []
    var diagnostics: [ModDiagnostic] = []
    var conflicts: [ModConflict] = []
    var bloodFX: [BloodFXCheck] = []
    /// Names that data files refer to that are not textures or effects inside the imported mods
    /// (usually the game's own assets). Information only.
    var externalNames: [String: [String]] = [:]
    var declaredGraphics = 0

    var bloodFXPassed: Bool { !bloodFX.isEmpty && !bloodFX.contains { $0.status == .fail || $0.status == .warning } }
    var errors: Int { diagnostics.filter { $0.severity == .error }.count }
    var warnings: Int { diagnostics.filter { $0.severity == .warning }.count }
}

enum ModIntelligence {
    /// Printable identifiers (≥ 4 chars of [A-Za-z0-9_.-], starting with a letter) in inflated resource data.
    /// This is the `strings` technique: it reads no structure and so cannot misread one.
    static func identifiers(in data: Data, limit: Int = 8000) -> [String] {
        var out = Set<String>()
        var cur = [UInt8]()
        func flush() {
            if cur.count >= 4, cur.count <= 64, let f = cur.first, (f >= 0x41 && f <= 0x5A) || (f >= 0x61 && f <= 0x7A) {
                out.insert(String(decoding: cur, as: UTF8.self).lowercased())
            }
            cur.removeAll(keepingCapacity: true)
        }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            for b in raw {
                let ok = (b >= 0x30 && b <= 0x39) || (b >= 0x41 && b <= 0x5A) || (b >= 0x61 && b <= 0x7A) || b == 0x5F || b == 0x2E || b == 0x2D
                if ok { cur.append(b) } else { flush() }
                if out.count >= limit { break }
            }
        }
        flush()
        return out.sorted()
    }

    static let bloodDataNames = ["bloodfx", "decals", "vfxpedinfo", "vfxweaponinfo", "vfxinfo", "vfxmaterial", "vfxfogvolumeinfo", "vfxwheelinfo"]

    static func isBloodData(_ path: String) -> Bool {
        let n = ((path.lowercased() as NSString).lastPathComponent as NSString).deletingPathExtension
        return bloodDataNames.contains { n.hasPrefix($0) } || (n.contains("blood") && ModIntegrity.textExtensions.contains((path as NSString).pathExtension.lowercased()))
    }

    static func isDecalTexture(_ path: String, _ texture: String) -> Bool {
        // A decal is a texture named like one, or any texture of a decal dictionary (fxdecal*.ytd, *decal*.ytd).
        // Other textures that merely live in a blood-named file (e.g. a particle sprite sheet) are not assumed to be decals.
        let t = texture.lowercased()
        let file = ((path.lowercased() as NSString).lastPathComponent as NSString).deletingPathExtension
        return file.contains("decal") || ["blood", "decal", "splat", "gore", "wound"].contains { t.contains($0) }
    }

    /// Normal/specular/mask companions of a decal: opaque and alpha-less by design.
    static func isCompanionMap(_ t: TextureRequirement) -> Bool {
        let n = t.name.lowercased()
        return t.format == 0x32495441 || t.format == 0x31495441 || ["_n", "_nm", "_nrm", "_normal", "_bump", "_s", "_spec", "_specular"].contains { n.hasSuffix($0) }
    }

    /// Install-relevant files (data, resources, archives); readmes, images and OIV metadata are not "game files".
    static func isGameFile(_ path: String) -> Bool {
        let lower = path.lowercased()
        let ext = (lower as NSString).pathExtension
        let name = (lower as NSString).lastPathComponent
        if ["assembly.xml", "icon.png", "readme.txt", "license.txt"].contains(name) || name.hasPrefix("readme") { return false }
        if ["png", "jpg", "jpeg", "txt", "md", "pdf", "url", "html", "htm"].contains(ext) { return false }
        return ModFileCategory.classify(lower) != .package
    }

    /// Profiles each mod (deep) and analyses them together. `names` labels the mods (defaults to file names).
    static func analyze(_ inputs: [URL], names: [String]? = nil, options: UniversalModEngine.Options,
                        cancel: CancelFlag = CancelFlag(), progress: @escaping (String) -> Void = { _ in }) throws -> ModIntelligenceReport {
        var profiles: [(String, ModFunctionalityProfile)] = []
        for (i, u) in inputs.enumerated() {
            if cancel.isSet { throw ZipError.cancelled }
            let name = names?[i] ?? u.lastPathComponent
            progress("Profiling \(name) (\(i + 1) of \(inputs.count))")
            profiles.append((name, try ModIntegrity.profile(u, options: options, cancel: cancel, deep: true)))
        }
        progress("Building dependency graph")
        return analyze(profiles: profiles, budget: options.budget)
    }

    static func analyze(profiles: [(String, ModFunctionalityProfile)], budget: GraphicsBudget) -> ModIntelligenceReport {
        var rep = ModIntelligenceReport()
        rep.mods = profiles.map(\.0)
        for (mod, p) in profiles { analyzeOne(mod, p, budget: budget, into: &rep) }
        conflicts(profiles, into: &rep)
        bloodFX(profiles, into: &rep)
        rep.diagnostics.sort { ($0.severity, $1.asset) > ($1.severity, $0.asset) }
        return rep
    }

    private static func analyzeOne(_ mod: String, _ p: ModFunctionalityProfile, budget: GraphicsBudget, into rep: inout ModIntelligenceReport) {
        func diag(_ s: DiagnosticSeverity, _ code: String, _ asset: String, _ what: String, _ why: String,
                  repair: RepairAction? = nil, manual: String? = nil) {
            rep.diagnostics.append(ModDiagnostic(severity: s, code: code, mod: mod, asset: asset, what: what, why: why, repair: repair, manual: manual))
        }
        let files = p.files.values.sorted { $0.path < $1.path }
        rep.fileCount += files.count
        // texture name -> owning dictionaries; effect identifier -> owning .ypt
        var textureOwners: [String: [String]] = [:]
        var textureData: [String: Set<String>] = [:]
        var effectOwners: [String: [String]] = [:]
        for f in files {
            for c in GTAModCategory.classify(f.path) { rep.categories[c, default: 0] += 1 }
            for t in f.textures ?? [] {
                textureOwners[t.name.lowercased(), default: []].append(f.path)
                textureData[t.name.lowercased(), default: []].insert("\(t.format)x\(t.width)x\(t.height)x\(t.mips)|\(t.stats[t.width]?.meanAlpha ?? -1)")
            }
            if (f.path as NSString).pathExtension.lowercased() == "ypt" {
                for s in f.strings ?? [] where s.count >= 5 && s.contains("_") { effectOwners[s, default: []].append(f.path) }
            }
        }

        // Duplicate files (identical content at two paths).
        var bySHA: [String: [String]] = [:]
        for f in files where f.bytes > 0 && !f.sha256.isEmpty && f.category != .package && f.category != .archive { bySHA[f.sha256, default: []].append(f.path) }
        for (_, paths) in bySHA where paths.count > 1 {
            diag(.info, "duplicate-file", paths[0], "\(paths.count) identical copies: \(paths.joined(separator: ", "))",
                 "Not an error on its own (installers often ship the same file for several targets), but each copy is installed and costs storage.",
                 manual: "Keep both unless you know only one install location is used.")
        }
        for (name, owners) in textureOwners where Set(owners).count > 1 && (textureData[name]?.count ?? 0) > 1 {
            diag(.warning, "texture-name-clash", owners[0], "Texture \"\(name)\" exists with different contents in \(Set(owners).sorted().joined(separator: ", ")).",
                 "Which copy the game uses depends on load order: the effect may look different from what you expect.",
                 manual: "Check which dictionary is installed last, or keep only one.")
        }

        for f in files {
            let ext = (f.path as NSString).pathExtension.lowercased()
            if let e = f.openError {
                diag(.error, "unreadable", f.path, "Does not open: \(e).",
                     f.category == .package || f.category == .archive ? "Everything inside it is unavailable to the game and to this app." : "The game cannot load a damaged resource; whatever it provides is missing.",
                     manual: "Re-download the mod or extract this file again.")
            }
            if let m = f.oivMissingSources, m > 0 {
                diag(.error, "oiv-missing-source", f.path, "\(m) install operation(s) refer to content files that are not in the package.",
                     "OpenIV cannot install those files: the parts of the mod they carry never reach the game.",
                     manual: "Get a complete copy of the package from its author.")
            }
            if let members = f.rpfMembers {
                let enc = members.values.filter { $0 == "encrypted" }.count
                if enc > 0 {
                    diag(.warning, "rpf-encrypted", f.path, "\(enc) encrypted member(s).",
                         "This app cannot read AES/NG-encrypted entries, so they are neither checked nor optimised (they are kept as they are).",
                         manual: "Decrypt the archive with a PC tool if you need these files optimised.")
                }
            }
            if f.pageMapConsistent == false {
                diag(.warning, "page-map", f.path, "The resource's page map does not match its page flags.",
                     "The game sizes the resource from these values; a mismatch is a sign of a damaged or non-standard export.",
                     manual: "Re-export the file with the tool that created it.")
            }
            if let d = f.declaredGraphics {
                rep.declaredGraphics += d
                let estimate = (f.textures ?? []).reduce(0) { $0 + (TextureFormatInfo.chainBytes(format: $1.format, width: $1.width, height: $1.height, mips: $1.mips) ?? 0) }
                if let limit = budget.perFileBytes, max(d, estimate) > limit {
                    diag(.warning, "over-budget", f.path, "Needs \(GraphicsBudget.mb(max(d, estimate))) of graphics memory (budget \(GraphicsBudget.mb(limit))).",
                         "A dictionary the game cannot allocate is not loaded, so everything it provides (for a blood mod: the decals) silently disappears.",
                         repair: .fitToBudget)
                } else if ext == "ytd", estimate > 0, d >= estimate * 2, d - estimate >= 1 << 20 {
                    diag(.info, "declared-oversized", f.path, "Declares \(GraphicsBudget.mb(d)) of graphics memory for \(GraphicsBudget.mb(estimate)) of texture data.",
                         "The game allocates the declared size. A tighter page layout lowers it without changing a single pixel.",
                         repair: .losslessRepack)
                }
            }
            for t in f.textures ?? [] {
                rep.textureCount += 1
                let layout = TextureFormatInfo.layout(t.format)
                if layout == nil {
                    diag(.warning, "unknown-format", f.path, "Texture \"\(t.name)\": \(TextureFormatInfo.name(t.format)) is not a format this app can decode.",
                         "It cannot be verified or reduced; it is kept exactly as it is.")
                } else if layout!.blockCompressed && (t.width % 4 != 0 || t.height % 4 != 0) && t.width >= 4 && t.height >= 4 {
                    diag(.warning, "bc-dimensions", f.path, "Texture \"\(t.name)\" is \(t.width)×\(t.height), not a multiple of 4 in a block-compressed format.",
                         "Block-compressed textures are stored in 4×4 blocks; some drivers and tools reject other sizes.",
                         manual: "Re-export the texture at a multiple of 4 (ideally a power of two).")
                }
                guard isDecalTexture(f.path, t.name), !isCompanionMap(t) else { continue }
                let top = t.stats[t.width]
                if !t.alphaCapable {
                    diag(.warning, "decal-no-alpha-format", f.path, "Decal texture \"\(t.name)\" uses \(TextureFormatInfo.name(t.format)), which has no alpha channel.",
                         "A decal without transparency is drawn as a solid rectangle, or not blended at all, unless the effect takes its shape from another texture.",
                         manual: "If this is the visible splatter, re-export it as DXT5 with its alpha mask.")
                } else if let top, top.transparent == 0, top.meanAlpha >= 254.5 {
                    diag(.warning, "decal-opaque", f.path, "Decal texture \"\(t.name)\" is fully opaque (no transparent texel).",
                         "Splatters and wounds take their shape from transparency; a fully opaque one shows as a square, unless it is a normal/specular companion map.",
                         manual: "Check that the right texture was exported; normal maps (_n) are normally opaque.")
                }
                if t.mips <= 1 && max(t.width, t.height) > 128 {
                    diag(.info, "decal-no-mips", f.path, "Decal texture \"\(t.name)\" (\(t.width)×\(t.height)) has no mipmaps.",
                         "Without smaller levels it may shimmer at a distance and the game cannot stream a smaller copy. Many decal mods ship this way and work.",
                         manual: "Generating new mip levels needs a block encoder this app does not include; re-export with mipmaps on a PC if needed.")
                }
            }
        }

        // Dependencies by literal name.
        var resolved = Set<String>()
        for f in files {
            for w in f.tokens ?? [] {
                if let owners = textureOwners[w] {
                    for o in Set(owners) where o != f.path { rep.edges.append(.init(kind: .dataTexture, from: f.path, to: o, name: w)) }
                    resolved.insert(w)
                } else if let owners = effectOwners[w], w.count >= 5 {
                    for o in Set(owners) where o != f.path { rep.edges.append(.init(kind: .dataEffect, from: f.path, to: o, name: w)) }
                    resolved.insert(w)
                } else if isBloodData(f.path), w.contains("_"), w.count >= 6, w.first?.isLetter == true,
                          ["blood", "splat", "decal", "gore", "wound", "ptfx", "fx_"].contains(where: { w.contains($0) }) {
                    rep.externalNames[w, default: []].append(mod + ": " + f.path)
                }
            }
            if f.category == .modelWithTextures || (f.path as NSString).pathExtension.lowercased() == "ypt" {
                let own = Set((f.textures ?? []).map { $0.name.lowercased() })
                for s in f.strings ?? [] where !own.contains(s) {
                    if let owners = textureOwners[s] {
                        for o in Set(owners) where o != f.path { rep.edges.append(.init(kind: .resourceTexture, from: f.path, to: o, name: s)) }
                    }
                }
            }
            for target in f.oivTargets ?? [] { rep.edges.append(.init(kind: .installs, from: f.path, to: target, name: (target as NSString).lastPathComponent)) }
        }
        rep.edges = Array(Set(rep.edges)).sorted { ($0.kind.rawValue, $0.from, $0.name) < ($1.kind.rawValue, $1.from, $1.name) }
        if !rep.externalNames.isEmpty && files.contains(where: { isBloodData($0.path) }) {
            let sample = rep.externalNames.keys.sorted().prefix(8).joined(separator: ", ")
            diag(.info, "external-names", "", "\(rep.externalNames.count) blood/effect name(s) in the mod's data are not textures or effects inside the download (e.g. \(sample)).",
                 "These are normally the game's own effects or decal IDs. If the mod expects them from ANOTHER mod, that mod must also be installed.",
                 manual: "Read the mod's install instructions for required companion mods.")
        }
        for f in files where f.category == .script || f.category == .plugin || ["asi", "dll"].contains((f.path as NSString).pathExtension.lowercased()) {
            if ["asi", "dll", "lua", "cs", "js"].contains((f.path as NSString).pathExtension.lowercased()) {
                diag(.info, "script", f.path, "Script/plugin file.", "Scripts are analysed but never executed or modified by this app.")
            }
        }
    }

    private static func conflicts(_ profiles: [(String, ModFunctionalityProfile)], into rep: inout ModIntelligenceReport) {
        guard profiles.count > 1 else { return }
        // game file name -> [(mod, path, sha)]
        var byName: [String: [(String, String, String)]] = [:]
        for (mod, p) in profiles {
            var seen = Set<String>()
            for f in p.files.values where isGameFile(f.path) && f.bytes > 0 {
                let key = (f.path.lowercased() as NSString).lastPathComponent
                guard seen.insert(key + "|" + f.sha256).inserted else { continue }
                byName[key, default: []].append((mod, f.path, f.sha256))
            }
        }
        for (name, list) in byName {
            let mods = Set(list.map(\.0))
            guard mods.count > 1, Set(list.map(\.2)).count > 1 else { continue }
            let blood = isBloodData(name) || TextureUseCategory.classify(name) == .bloodDecal || name.contains("blood")
            rep.conflicts.append(ModConflict(gameFile: name, sources: list.map { "\($0.0): \($0.1)" }.sorted(), bloodChain: blood))
        }
        rep.conflicts.sort { ($0.bloodChain ? 0 : 1, $0.gameFile) < ($1.bloodChain ? 0 : 1, $1.gameFile) }
        for c in rep.conflicts {
            rep.diagnostics.append(ModDiagnostic(severity: c.bloodChain ? .warning : .info, code: "conflict", mod: c.sources.map { $0.components(separatedBy: ":")[0] }.joined(separator: " + "),
                asset: c.gameFile, what: "\(c.sources.count) mods ship different versions of \(c.gameFile).",
                why: "Only the one installed last is used. " + (c.bloodChain ? "For blood effects this mixes one mod's data with another mod's textures or particles, a common reason splatters stop appearing." : ""),
                manual: "Install only one of them, or install all of one mod's blood files last."))
        }
        // Mixed blood chain: two mods both carry part of the blood chain, but different parts.
        var chain: [String: Set<String>] = [:]
        for (mod, p) in profiles {
            for f in p.files.values where isGameFile(f.path) && (isBloodData(f.path) || TextureUseCategory.classify(f.path) == .bloodDecal) {
                chain[mod, default: []].insert((f.path.lowercased() as NSString).lastPathComponent)
            }
        }
        let chainMods = chain.filter { !$0.value.isEmpty }
        if chainMods.count > 1 {
            let all = chainMods.values.reduce(Set<String>()) { $0.union($1) }
            for (mod, files) in chainMods.sorted(by: { $0.key < $1.key }) where files != all {
                let missing = all.subtracting(files).sorted()
                rep.diagnostics.append(ModDiagnostic(severity: .warning, code: "mixed-blood-chain", mod: mod, asset: "",
                    what: "\(mod) does not replace \(missing.joined(separator: ", ")), which another imported blood mod replaces.",
                    why: "With both installed, those files come from the other mod while the rest come from \(mod): effect data, decal textures and particles from different mods may not match.",
                    manual: "Uninstall the other blood mod (restore its files) before installing this one."))
            }
        }
    }

    private static func bloodFX(_ profiles: [(String, ModFunctionalityProfile)], into rep: inout ModIntelligenceReport) {
        let all = profiles.flatMap { (mod, p) in p.files.values.map { (mod, $0) } }
        let bloodTextures = all.flatMap { (mod, f) in (f.textures ?? []).filter { isDecalTexture(f.path, $0.name) && !isCompanionMap($0) }.map { (mod, f, $0) } }
        let bloodData = all.filter { isBloodData($0.1.path) }
        let ypt = all.filter { ($0.1.path as NSString).pathExtension.lowercased() == "ypt" }
        let groundDecals = bloodTextures.filter { item in
            let path = item.1.path.lowercased(), name = item.2.name.lowercased()
            return path.contains("decal") || ["splat", "pool", "ground", "impact", "fxdecal"].contains { name.contains($0) }
        }
        let bodyWounds = bloodTextures.filter { item in
            let path = item.1.path.lowercased(), name = item.2.name.lowercased()
            return ["wound", "bullet", "body", "hit"].contains { path.contains($0) || name.contains($0) }
        }
        guard !bloodTextures.isEmpty || !bloodData.isEmpty || !ypt.isEmpty || profiles.contains(where: { $0.1.purpose == .blood }) else { return }
        var c: [BloodFXCheck] = []
        c.append(bloodTextures.isEmpty
            ? .init(name: "Blood / decal textures present", status: .warning, detail: "No blood/decal texture was identified in the import; the mod may depend on base-game assets or a companion mod.")
            : .init(name: "Blood / decal textures present", status: .pass, detail: "\(bloodTextures.count) candidate texture(s) in \(Set(bloodTextures.map { $0.1.path }).count) dictionary/ies. Names are heuristic evidence, not proof the game draws them."))
        c.append(groundDecals.isEmpty
            ? .init(name: "Ground splatter / decal textures", status: .warning, detail: "No clearly named ground-decal or splatter texture was identified. Body-wound textures alone do not establish that ground decals are present.")
            : .init(name: "Ground splatter / decal textures", status: .pass, detail: "\(groundDecals.count) candidate ground/decal texture(s): " + groundDecals.prefix(8).map { $0.2.name }.joined(separator: ", ")))
        c.append(bodyWounds.isEmpty
            ? .init(name: "Body wound textures", status: .warning, detail: "No clearly named body-wound texture was identified.")
            : .init(name: "Body wound textures", status: .pass, detail: "\(bodyWounds.count) candidate wound texture(s)."))
        let broken = all.filter { $0.1.openError != nil && ([.textureDictionary, .modelWithTextures, .package, .archive].contains($0.1.category) || isBloodData($0.1.path)) }
        let missingSrc = all.reduce(0) { $0 + ($1.1.oivMissingSources ?? 0) }
        c.append(broken.isEmpty && missingSrc == 0
            ? .init(name: "Required files open and are included", status: .pass, detail: "Every texture dictionary, particle file, archive and install operation opens and has its content.")
            : .init(name: "Required files open and are included", status: .fail, detail: broken.map { "\($0.1.path): \($0.1.openError ?? "")" }.joined(separator: "; ") + (missingSrc > 0 ? " \(missingSrc) OIV content file(s) missing." : "")))
        let noAlpha = bloodTextures.filter { !$0.2.alphaCapable }
        let opaque = bloodTextures.filter { t in t.2.alphaCapable && (t.2.stats[t.2.width].map { $0.transparent == 0 && $0.meanAlpha >= 254.5 } ?? false) }
        c.append(bloodTextures.isEmpty ? .init(name: "Decal transparency", status: .notApplicable, detail: "No decal textures.")
            : (noAlpha.isEmpty && opaque.isEmpty
               ? .init(name: "Decal transparency", status: .pass, detail: "Every decal texture has an alpha channel with transparent texels.")
               : .init(name: "Decal transparency", status: .warning, detail: "Without transparency: " + (noAlpha + opaque).map { $0.2.name }.prefix(10).joined(separator: ", ") + ". (Normal/specular companion maps are excluded from this check.)")))
        let dataTex = rep.edges.filter { $0.kind == .dataTexture }.count
        let dataFx = rep.edges.filter { $0.kind == .dataEffect }.count
        c.append(bloodData.isEmpty ? .init(name: "Data references resolve", status: .notApplicable, detail: "No blood/vfx data file (bloodfx.dat, decals.dat, vfx*.dat) in the import.")
            : .init(name: "Data references resolve", status: .pass, detail: "\(dataTex) texture and \(dataFx) particle-effect link(s) were found inside the imported files."))
        // Names the data uses that the import does not supply: reported separately, never counted as resolved.
        if !bloodData.isEmpty, !rep.externalNames.isEmpty {
            c.append(.init(name: "External game-effect references", status: .warning, detail: "\(rep.externalNames.count) effect/decal name(s) are not supplied by this import and may rely on Black Port's base-game resource registry. They cannot be verified by static file inspection."))
        }
        c.append(ypt.isEmpty ? .init(name: "Particle effects", status: .notApplicable, detail: "No .ypt particle file in the import; the game's own particles are used.")
            : .init(name: "Particle effects", status: ypt.allSatisfy { $0.1.openError == nil } ? .pass : .fail,
                    detail: "\(ypt.count) particle file(s): " + ypt.map { "\($0.1.path) (\(($0.1.textures ?? []).count) texture(s))" }.joined(separator: ", ")))
        let over = rep.diagnostics.filter { $0.code == "over-budget" }
        c.append(over.isEmpty ? .init(name: "Graphics memory", status: .pass, detail: "No texture dictionary is above the budget set in Settings ▸ Processing.")
            : .init(name: "Graphics memory", status: .fail, detail: over.map(\.asset).joined(separator: ", ") + " above budget: the game may not load them, and the decals disappear. Use Repair ▸ Fit to budget."))
        let blood = rep.conflicts.filter(\.bloodChain)
        let mixed = rep.diagnostics.filter { $0.code == "mixed-blood-chain" }
        c.append(profiles.count < 2 ? .init(name: "No conflicting blood mods", status: .notApplicable, detail: "Import several mods together to check them against each other.")
            : (blood.isEmpty && mixed.isEmpty ? .init(name: "No conflicting blood mods", status: .pass, detail: "No two imported mods replace the same blood file with different contents.")
               : .init(name: "No conflicting blood mods", status: .warning, detail: "\(blood.count) blood file(s) replaced by more than one mod; \(mixed.count) partial overlap(s). Install only one blood mod.")))
        c.append(.init(name: "Verified in game", status: .notApplicable, detail: "Not possible on this device. These checks are static: they prove the files are present, readable, transparent and consistent, not that the game draws them."))
        rep.bloodFX = c
    }

    // MARK: Repair

    /// Runs a repair into `outputDirectory` (a new file; the original is untouched). The export is verified
    /// against the original by UniversalModEngine/ModIntegrity; a failed verification exports nothing.
    static func repair(_ input: URL, action: RepairAction, outputDirectory: URL, base: UniversalModEngine.Options,
                       cancel: CancelFlag = CancelFlag(), progress: @escaping (String) -> Void = { _ in }) throws -> UniversalModEngine.OptimizeResult {
        var o = base
        o.verifyExport = true
        switch action {
        case .losslessRepack:
            // Nothing above any limit: the engine only rebuilds page layouts (pixels identical) and re-deflates.
            o.policy = TextureReductionPolicy(maxEdge: 16384)
            o.policy.resample = false
            o.policy.convertOpaqueDXT5 = false
            o.budget.perFileBytes = nil
            o.budget.categoryMaxEdge = [:]
        case .fitToBudget:
            if o.budget.perFileBytes == nil { o.budget.perFileBytes = GraphicsBudget.automaticBytes }
        }
        return try UniversalModEngine.optimize(input, outputDirectory: outputDirectory, options: o, cancel: cancel, progress: progress)
    }

    /// Markdown report for sharing.
    static func markdown(_ r: ModIntelligenceReport) -> String {
        var s = "# YTD Studio mod intelligence report\n\nMods: \(r.mods.joined(separator: ", "))\n\n"
        s += "Files \(r.fileCount) • textures \(r.textureCount) • declared graphics memory \(GraphicsBudget.mb(r.declaredGraphics)) • \(r.errors) error(s), \(r.warnings) warning(s)\n\n"
        s += "All results are static checks of the files. Nothing was tested in the game.\n\n"
        if !r.bloodFX.isEmpty {
            s += "## Blood FX validation\n\n"
            for c in r.bloodFX { s += "- **\(c.status.rawValue)** \(c.name): \(c.detail)\n" }
            s += "\n"
        }
        s += "## Problems\n\n"
        for d in r.diagnostics {
            s += "- **\(d.severity.label)** [\(d.mod)] \(d.asset.isEmpty ? "" : "`\(d.asset)` — ")\(d.what)\n  - Why: \(d.why)\n"
            if let a = d.repair { s += "  - Automatic repair: \(a.rawValue)\n" }
            if let m = d.manual { s += "  - Needs you: \(m)\n" }
        }
        if !r.conflicts.isEmpty {
            s += "\n## Conflicts\n\n"
            for c in r.conflicts { s += "- `\(c.gameFile)`\(c.bloodChain ? " (blood chain)" : ""): \(c.sources.joined(separator: "; "))\n" }
        }
        s += "\n## Dependencies (\(r.edges.count))\n\n"
        for e in r.edges.prefix(500) { s += "- \(e.kind.rawValue): `\(e.from)` → `\(e.to)` (\(e.name))\n" }
        return s
    }
}
