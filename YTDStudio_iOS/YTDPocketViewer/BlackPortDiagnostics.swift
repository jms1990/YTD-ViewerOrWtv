import Foundation

// Diagnostics for the GTA V iOS port runtime ("Black Port" target): where each OIV operation ends up under the
// port's installer rules, the blood/decal dependency chain with per-asset status and memory, and the port's own
// log read back into actions. Rules: app/Source/NativeOIV.m (oivContent: <archive>/<add>/<text>/<xml> only; edits
// only on loose files), app/Source/NativeAssets.m (paths, archive within archive, 16 MB), docs/MODS.md
// ("Replacing files inside an archive that is inside another archive — Not yet"; "Adding a brand-new file to one of
// the game's archives — Not yet"). MIT, GTA V iOS port contributors. Nothing here was run on the port.

struct OIVInstallItem: Identifiable, Codable {
    enum Status: String, Codable { case loads = "Loads", mustReplace = "Must replace an existing game file", ignored = "Left out by the port" }
    var id: String { "\(operation)|\(gamePath)|\(source ?? "")" }
    let operation: String
    let source: String?
    /// The staged path of the package content ("content/…"), to link it to the file profile.
    let contentPath: String?
    let gamePath: String
    let status: Status
    let message: String
}

/// The game's file index the port writes (Library/Caches/game-file-index.txt inside the port's data folder):
/// "# game file index v1 …" then one "archive/path/inside" per line.
struct PortGameIndex {
    var paths: Set<String> = []
    /// Lines starting with "@": files in archives inside other archives, which the port's mod loader can't change yet
    /// (EngineHost.c, pg_index_walk). They exist in the game, but a mod can't replace them.
    var nestedPaths: Set<String> = []
    var version = ""
    static func parse(_ text: String) -> PortGameIndex {
        var i = PortGameIndex()
        for line in text.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("#") { if line.hasPrefix("# game file index") { i.version = String(line.dropFirst(18)) }; continue }
            let p = line.trimmingCharacters(in: .whitespaces).lowercased()
            guard !p.isEmpty else { continue }
            if p.hasPrefix("@") { let q = String(p.dropFirst()); i.paths.insert(q); i.nestedPaths.insert(q) } else { i.paths.insert(p) }
        }
        return i
    }
    func contains(_ gamePath: String) -> Bool { paths.contains(gamePath.lowercased()) }
    func isNested(_ gamePath: String) -> Bool { nestedPaths.contains(gamePath.lowercased()) }
}

enum PortOIVResolver {
    /// The operations of an .oiv as the port's installer would apply them.
    static func plan(_ pkg: OIVPackage, index: PortGameIndex? = nil) -> [OIVInstallItem] {
        pkg.operations.map { op in
            let raw = (op.archiveChain + [op.target]).map { $0.replacingOccurrences(of: "\\", with: "/").trimmingCharacters(in: CharacterSet(charactersIn: "/ ")) }
                .filter { !$0.isEmpty }.joined(separator: "/")
            let game = IOSPortRules.translate(raw)
            let lower = game.lowercased()
            let rpfLevels = lower.components(separatedBy: ".rpf/").count - 1
            let content = op.source.map { "content/" + $0.replacingOccurrences(of: "\\", with: "/") }
            func item(_ s: OIVInstallItem.Status, _ m: String) -> OIVInstallItem {
                OIVInstallItem(operation: op.action.rawValue, source: op.source, contentPath: content, gamePath: game, status: s, message: m)
            }
            switch op.action {
            case .delete:
                return item(.ignored, "<delete> is not an operation the port's installer applies (only <add>, <text> and <xml>).")
            case .textAppend, .unsupported where op.detail.lowercased().contains("xml") || op.detail.lowercased().contains("text") || op.action == .textAppend:
                if rpfLevels > 0 { return item(.ignored, "Edit of a file inside an archive: the port edits only loose files.") }
                return item(.loads, "Edit of a loose game file.")
            case .unsupported:
                return item(.ignored, "Operation the port's installer doesn't apply: \(op.detail)")
            case .add:
                if rpfLevels >= 2 || index?.isNested(game) == true { return item(.ignored, "Inside an archive within an archive (\(game)): the port doesn't load files there yet.") }
                if rpfLevels == 1 {
                    if let index {
                        return index.contains(game) ? item(.loads, "Replaces a file the game has (checked against the game's file index).")
                                                    : item(.ignored, "The game has no \(game): new files inside the game's archives aren't supported by the port.")
                    }
                    return item(.mustReplace, "Goes inside \(game.components(separatedBy: ".rpf/")[0]).rpf: it loads only if the game already has this file there (import the game's file index to check).")
                }
                if lower.hasPrefix("x64/dlcpacks/") && lower.hasSuffix("/dlc.rpf") { return item(.loads, "Add-on pack: added to the game's pack list.") }
                return item(.loads, "Loose game file: replaced whole.")
            }
        }
    }
}

// MARK: Blood chain

struct BloodAsset: Identifiable, Codable {
    enum Validation: String, Codable { case valid = "Valid", missing = "Missing", invalid = "Invalid", notLoaded = "Not loaded by the port", unknown = "Not checked" }
    var id: String { path }
    let role: BloodRole
    let path: String
    /// Where the port puts it (OIV) or nil for loose / unknown installs.
    var gamePath: String?
    var installStatus: OIVInstallItem.Status?
    var references: [String] = []
    var referencedBy: [String] = []
    var textures: Int = 0
    var transparentTextures: Int = 0
    var archiveBytes = 0, gpuBytes = 0, peakBytes = 0
    var validation: Validation = .unknown
    var notes: [String] = []
}

struct BloodChainReport: Codable {
    var assets: [BloodAsset] = []
    /// Roles with no asset in the mod (the game's own assets are then used for them).
    var rolesMissing: [BloodRole] = []
    /// Port settings that affect a role (evidence from the port's source), shown with the report.
    var runtimeNotes: [String] = []
    func assets(_ r: BloodRole) -> [BloodAsset] { assets.filter { $0.role == r } }
    /// A role is complete when every asset of it is valid and loads.
    func roleStatus(_ r: BloodRole) -> BloodAsset.Validation {
        let a = assets(r)
        if a.isEmpty { return .unknown }
        if a.contains(where: { $0.validation == .missing }) { return .missing }
        if a.contains(where: { $0.validation == .invalid }) { return .invalid }
        if a.contains(where: { $0.validation == .notLoaded }) { return .notLoaded }
        return a.allSatisfy { $0.validation == .valid } ? .valid : .unknown
    }
    var markdown: String {
        var s = "# Blood effect dependency report\n\n"
        for r in BloodRole.allCases {
            s += "## \(r.rawValue): \(assets(r).isEmpty ? "not in this mod (the game's own assets are used)" : roleStatus(r).rawValue)\n\n"
            for a in assets(r) {
                s += "- `\(a.path)`" + (a.gamePath.map { " → `\($0)`" } ?? "") + ": \(a.validation.rawValue); \(a.textures) texture(s), \(a.transparentTextures) with transparency; "
                s += "stored \(GraphicsBudget.mb(a.archiveBytes)), GPU \(GraphicsBudget.mb(a.gpuBytes)), peak \(GraphicsBudget.mb(a.peakBytes))"
                if !a.references.isEmpty { s += "; refers to " + a.references.prefix(12).joined(separator: ", ") }
                if !a.referencedBy.isEmpty { s += "; used by " + a.referencedBy.prefix(6).joined(separator: ", ") }
                s += a.notes.isEmpty ? "\n" : "\n  - " + a.notes.joined(separator: "\n  - ") + "\n"
            }
            s += "\n"
        }
        if !runtimeNotes.isEmpty { s += "## Port settings that affect blood\n\n" + runtimeNotes.map { "- \($0)" }.joined(separator: "\n") + "\n" }
        s += "\nStatic checks only: nothing was tested in the game.\n"
        return s
    }
}

enum BloodChainAnalyzer {
    static let particleQualityNote = "The port starts the game with -particleQuality=0 (Low) on its Ultra Performance, Battery, Performance and Balanced presets, and particle quality can't be set apart from the preset (app/App/GraphicsOptions.swift). Blood splatter and the ground decals it leaves are particle effects; wounds on bodies are ped damage decals and don't depend on it. If wounds show but splatter doesn't, test with the port's Quality preset or higher (particleQuality=1). Not verified in the game."

    /// Builds the chain from a profile (deep), its estimate and, for .oiv mods, the port install plan.
    /// `exported` is the export's profile: assets present in the original must still be there and keep transparency.
    static func analyze(original: ModFunctionalityProfile, estimate: ModRuntimeEstimate, install: [OIVInstallItem] = [],
                        exported: ModFunctionalityProfile? = nil, portReport: IOSPortReport? = nil) -> BloodChainReport {
        var rep = BloodChainReport()
        let costs = Dictionary(estimate.files.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        let byContent = Dictionary(install.compactMap { i in i.contentPath.map { ($0.lowercased(), i) } }, uniquingKeysWith: { a, _ in a })
        let textureNames = Set(original.files.values.flatMap { ($0.textures ?? []).map { $0.name.lowercased() } })
        let effectNames = Set(original.files.values.filter { $0.path.lowercased().hasSuffix(".ypt") }.flatMap { $0.strings ?? [] })
        let portProblems = Dictionary((portReport?.problems ?? []).map { ($0.path.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        for f in original.files.values.sorted(by: { $0.path < $1.path }) {
            let names = (f.textures ?? []).map { $0.name.lowercased() }
            guard let role = BloodRole.classify(path: f.path, textureNames: names) else { continue }
            var a = BloodAsset(role: role, path: f.path)
            a.textures = names.count
            a.transparentTextures = (f.textures ?? []).filter { t in t.stats.values.contains { $0.transparent > 0.01 } }.count
            if let c = costs[f.path] { a.archiveBytes = c.archiveBytes; a.gpuBytes = c.gpuBytes; a.peakBytes = c.peakBytes }
            // References: words of data files that are texture or effect names of the mod; resources' identifiers.
            if let toks = f.tokens { a.references = toks.filter { textureNames.contains($0) || effectNames.contains($0) }.sorted() }
            if let strs = f.strings { a.references += strs.filter { textureNames.contains($0) && !names.contains($0) }.sorted() }
            let own = Set(names)
            a.referencedBy = original.files.values.filter { $0.path != f.path && !own.isDisjoint(with: Set($0.tokens ?? [])) }.map(\.path).sorted()
            // Install under the port.
            let key = f.path.lowercased()
            let installKey = byContent.keys.first { key.hasSuffix($0) }
            if let k = installKey, let i = byContent[k] { a.gamePath = i.gamePath; a.installStatus = i.status; if i.status != .loads { a.notes.append(i.message) } }
            else if let g = IOSPortRules.gamePath(f.path) { a.gamePath = g }
            // Validation.
            if let err = f.openError { a.validation = .invalid; a.notes.append("Does not open: \(err)") }
            else if let p = portProblems[key] { a.validation = p.level == .stops ? .invalid : .notLoaded; a.notes.append(p.message) }
            else if a.installStatus == .ignored { a.validation = .notLoaded }
            else { a.validation = .valid }
            if a.installStatus == .mustReplace { a.notes.append("Loads only if the game already has this file at that path.") }
            if let ex = exported {
                if let g = ex.files[f.path] ?? ex.files.first(where: { $0.key.lowercased().hasSuffix(key) })?.value {
                    let missing = Set(names).subtracting((g.textures ?? []).map { $0.name.lowercased() })
                    if !missing.isEmpty { a.validation = .missing; a.notes.append("Export lost texture(s): " + missing.sorted().joined(separator: ", ")) }
                    // Only textures still in the export: a lost texture is reported as missing above.
                    let lostAlpha = (f.textures ?? []).filter { o in
                        guard o.stats.values.contains(where: { $0.transparent > 0.01 }),
                              let n = (g.textures ?? []).first(where: { $0.name.lowercased() == o.name.lowercased() }) else { return false }
                        return !n.stats.values.contains { $0.transparent > 0.005 }
                    }
                    if !lostAlpha.isEmpty { a.validation = .invalid; a.notes.append("Transparency lost in the export: " + lostAlpha.map(\.name).joined(separator: ", ")) }
                    if g.openError != nil { a.validation = .invalid; a.notes.append("Exported file does not open: \(g.openError!)") }
                } else { a.validation = .missing; a.notes.append("Missing from the export.") }
            }
            if role == .splatterParticles, a.archiveBytes >= IOSPortRules.maxResourceInsideArchive, (a.gamePath ?? "").lowercased().contains(".rpf/") {
                a.notes.append("\(GraphicsBudget.mb(a.archiveBytes)): the port leaves out resources of 16 MB or more inside archives — the splatter particles would not load.")
                if a.validation == .valid { a.validation = .notLoaded }
            }
            rep.assets.append(a)
        }
        rep.rolesMissing = BloodRole.allCases.filter { rep.assets($0).isEmpty }
        if !rep.assets.isEmpty { rep.runtimeNotes.append(particleQualityNote) }
        return rep
    }
}

// MARK: Port log feedback

struct PortLogFinding: Identifiable, Codable {
    enum Kind: String, Codable { case ignoredFile = "File left out", versionProblem = "Wrong resource version", tooLarge = "Over 16 MB inside an archive",
                                 memoryLimit = "Memory limit", videoMemory = "Engine video memory", needsMemory = "Needs more memory",
                                 outOfMemory = "Out of memory", modInstalled = "Mod installed",
                                 unencryptedArchive = "Archive re-saved without encryption", soundDefinitionMissing = "Sound definition not found",
                                 pcOnlyStep = "PC-only step named by the game", other = "Other" }
    var id: String { kind.rawValue + "|" + line }
    let kind: Kind
    let line: String
    /// The file the line names (last path component), when it names one.
    var file: String?
    var megabytes: Double?
}

struct PortLogAnalysis {
    var findings: [PortLogFinding] = []
    /// Values read from the log, to calibrate the runtime.
    var limitMB: Int?
    var videoMemoryMB: Int?
    var gpuReadsBC: Bool?
    func apply(to rt: BlackPortRuntime) -> BlackPortRuntime {
        var r = rt
        if let l = limitMB { r.limitMB = l }
        if let b = gpuReadsBC { r.gpuReadsBC = b }
        if limitMB != nil || gpuReadsBC != nil { r.source = "calibrated from the port's log" }
        return r
    }
    /// Files the log blames, lower-cased names.
    var failingFiles: Set<String> { Set(findings.filter { [.ignoredFile, .versionProblem, .tooLarge, .needsMemory].contains($0.kind) }.compactMap { $0.file?.lowercased() }) }
}

enum PortLogParser {
    static func number(_ s: String, _ pattern: String) -> Double? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)), m.numberOfRanges > 1,
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return Double(s[r].replacingOccurrences(of: ",", with: "."))
    }
    static func fileName(_ s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "([A-Za-z0-9_\\-./\\\\]+\\.(?:ytd|ypt|ydr|ydd|yft|ymt|rpf|dat|meta|xml))", options: .caseInsensitive) else { return nil }
        let ms = re.matches(in: s, range: NSRange(s.startIndex..., in: s))
        // The file a "Mods:" line is about comes first; a container name may follow.
        guard let m = ms.first, let r = Range(m.range(at: 1), in: s) else { return nil }
        return (String(s[r]).replacingOccurrences(of: "\\", with: "/") as NSString).lastPathComponent
    }

    /// Reads the port's log (Settings › This device › Send log) or any pasted error text (including OCR of a screenshot).
    static func parse(_ text: String) -> PortLogAnalysis {
        var a = PortLogAnalysis()
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let l = line.lowercased()
            guard !l.isEmpty else { continue }
            var f: PortLogFinding?
            if l.contains("memory cap:"), let cap = number(line, "memory cap:\\s*([0-9]+)\\s*mb") {
                a.limitMB = Int(cap); f = PortLogFinding(kind: .memoryLimit, line: line, megabytes: cap)
            } else if l.contains("video memory for the engine") {
                if let v = number(line, "engine:\\s*([0-9]+)\\s*mb") { a.videoMemoryMB = Int(v) }
                if let lim = number(line, "memory limit\\s*([0-9]+)\\s*mb"), a.limitMB == nil { a.limitMB = Int(lim) }
                if l.contains("gpu reads bc") { a.gpuReadsBC = true } else if l.contains("bc textures decoded") { a.gpuReadsBC = false }
                f = PortLogFinding(kind: .videoMemory, line: line, megabytes: number(line, "engine:\\s*([0-9]+)\\s*mb"))
            } else if l.contains("over 16 mb") || l.contains("too large to hold") {
                f = PortLogFinding(kind: .tooLarge, line: line, file: fileName(line))
            } else if l.contains("made for gta v enhanced") || l.contains("made for another game version") || l.contains("expecting version") {
                f = PortLogFinding(kind: .versionProblem, line: line, file: fileName(line))
            } else if l.hasPrefix("mods:") && (l.contains("ignored") || l.contains("skipped") || l.contains("not supported")) {
                f = PortLogFinding(kind: .ignoredFile, line: line, file: fileName(line))
            } else if l.hasPrefix("mods: installed") {
                f = PortLogFinding(kind: .modInstalled, line: line)
            } else if l.contains("needs") && (l.contains(" mb") || l.contains("mb ")) && (l.contains("memory") || l.contains("switched off")) {
                f = PortLogFinding(kind: .needsMemory, line: line, file: fileName(line), megabytes: number(line, "needs\\s*(?:about\\s*)?([0-9]+(?:[.,][0-9]+)?)\\s*mb"))
            } else if l.contains("unencrypted archives no longer supported") {
                f = PortLogFinding(kind: .unencryptedArchive, line: line, file: fileName(line))
            } else if l.contains("failed to find") && (l.contains(".dat151") || l.contains(".dat54") || l.contains("_game.dat") || l.contains("_sounds.dat")) {
                f = PortLogFinding(kind: .soundDefinitionMissing, line: line, file: fileName(line))
            } else if l.contains("not enough memory") || l.contains("out of memory") || l.contains("jetsam") || l.contains("exc_resource") || l.contains("memory warning")
                        || (l.contains("read request") && l.contains("null")) {
                f = PortLogFinding(kind: .outOfMemory, line: line, file: fileName(line))
            }
            if let f { a.findings.append(f) }
            // The game's graphics-memory warning names a PC script; the same reduction is done here (Black Port ▸ Optimise).
            if l.contains("make_mod_rpf") {
                a.findings.append(PortLogFinding(kind: .pcOnlyStep, line: line, file: fileName(line)))
            }
        }
        return a
    }

    /// What YTD Studio does about each finding, in place of the PC workflow the game's messages describe.
    static func advice(_ f: PortLogFinding) -> String {
        switch f.kind {
        case .pcOnlyStep:
            return "The game suggests running make_mod_rpf.py on a computer. That is not needed: Black Port ▸ Optimise reduces the named file's textures to its budget on this iPhone (using the download's lower-resolution files first when they exist) and rebuilds the mod."
        case .unencryptedArchive:
            return "An archive in Mods was saved without encryption (NONE). GTA V iOS port ▸ Make port-ready rewrites the archive header as OPEN, which the port accepts; no PC tool is needed."
        case .soundDefinitionMissing:
            return "A sound definition (dat151/dat54) the mod's audio needs was not found. Lowering bitrate or sample rate cannot fix this: the mod's REL/dat files are missing, not installed, or (per the port's v1.4.1 notes) add-on sounds are not loaded yet."
        case .needsMemory, .tooLarge: return "Black Port ▸ Optimise with a smaller budget, or Fit to memory budget, reduces this file."
        case .versionProblem: return "Use the mod's Legacy files: Enhanced resources can't be converted safely."
        default: return ""
        }
    }

    /// Smaller caps for the mod's files the log blames: one halving step below their current largest texture,
    /// never below the role floor. Other files keep their caps ("re-optimise only what is necessary").
    static func caps(for log: PortLogAnalysis, estimate: ModRuntimeEstimate, existing: [String: [String: Int]]) -> (caps: [String: [String: Int]], matched: [String]) {
        var caps = existing, matched: [String] = []
        let failing = log.failingFiles
        let outOfMemory = log.findings.contains { $0.kind == .outOfMemory }
        for f in estimate.files {
            let name = (f.path.lowercased() as NSString).lastPathComponent
            guard failing.contains(name) || (outOfMemory && failing.isEmpty && f.path == estimate.responsible.first?.path) else { continue }
            matched.append(f.path)
            for t in f.textures {
                let floor = BlackPortPlanner.floorEdge(role: f.role, texture: t.name)
                let current = caps[f.path]?[t.name.lowercased()].flatMap { $0 > 0 ? $0 : nil } ?? max(t.width, t.height)
                let next = max(floor, current / 2)
                if next < current { caps[f.path, default: [:]][t.name.lowercased()] = next }
            }
        }
        return (caps, matched)
    }
}

// MARK: - Blood Effect Dependency Inspector

/// Splits the blood chain into the categories the effects use and names what blocks each one, when the data
/// supports it. Wounds on bodies are ped-damage textures; splatter and pools come from particle effects and
/// decals; they can fail independently, which is why wounds may work while splatter and ground decals don't.
enum BloodEffectCategory: String, CaseIterable, Codable {
    case bodyWounds = "Body wounds", bloodSplatter = "Blood splatter", groundDecals = "Ground decals", surfaceImpacts = "Surface impacts",
         particleEffects = "Particle effects", bloodPools = "Blood pools", textureDependencies = "Texture dependencies",
         shaderMaterial = "Shader / material dependencies"

    /// The category of one texture inside a blood asset (nil: not specific to one category).
    static func ofTexture(_ name: String, role: BloodRole) -> BloodEffectCategory? {
        let t = name.lowercased()
        if t.contains("pool") || t.contains("puddle") { return .bloodPools }
        if t.contains("impact") || t.contains("bullet_hole") || t.contains("hole") { return .surfaceImpacts }
        if t.contains("splat") || t.contains("spray") || t.contains("drip") { return .bloodSplatter }
        switch role {
        case .bodyWounds: return .bodyWounds
        case .groundDecals: return .groundDecals
        case .splatterParticles: return .particleEffects
        case .effectData: return nil
        }
    }
}

struct BloodInspectorEntry: Identifiable, Codable {
    var id: String { category.rawValue }
    let category: BloodEffectCategory
    var required: [String] = []
    var found: [String] = []
    var missing: [String] = []
    var unsupported: [String] = []
    var brokenReferences: [String] = []
    var gpuBytes = 0, peakBytes = 0
    var changedByOptimization: [String] = []
    var structurallyValid: Bool?
    /// The dependency that prevents the effect, when the data shows it.
    var blockers: [String] = []
    var notes: [String] = []
    var status: String {
        if !blockers.isEmpty { return "Blocked" }
        if found.isEmpty && required.isEmpty { return "Not in this mod" }
        if structurallyValid == false || !brokenReferences.isEmpty { return "Broken" }
        if !missing.isEmpty { return "Depends on game files" }
        return structurallyValid == true ? "Structurally valid" : "Found"
    }
}

enum BloodEffectInspector {
    /// `original` should be a deep profile (data-file words and resource identifiers are the references).
    static func inspect(original: ModFunctionalityProfile, estimate: ModRuntimeEstimate, install: [OIVInstallItem] = [],
                        exported: ModFunctionalityProfile? = nil, portReport: IOSPortReport? = nil) -> [BloodInspectorEntry] {
        let chain = BloodChainAnalyzer.analyze(original: original, estimate: estimate, install: install, exported: exported, portReport: portReport)
        var entries = Dictionary(uniqueKeysWithValues: BloodEffectCategory.allCases.map { ($0, BloodInspectorEntry(category: $0)) })
        let allTextures = Set(original.files.values.flatMap { ($0.textures ?? []).map { $0.name.lowercased() } })
        let costs = Dictionary(estimate.files.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        func exportedFile(_ p: String) -> FileRequirement? { exported.flatMap { $0.files[p] ?? $0.files.first { $0.key.lowercased().hasSuffix(p.lowercased()) }?.value } }

        for a in chain.assets {
            guard let f = original.files[a.path] else { continue }
            let assetCat: BloodEffectCategory = a.role == .bodyWounds ? .bodyWounds : a.role == .groundDecals ? .groundDecals : a.role == .splatterParticles ? .particleEffects : .textureDependencies
            var touched = Set<BloodEffectCategory>([assetCat])
            for t in f.textures ?? [] {
                let c = BloodEffectCategory.ofTexture(t.name, role: a.role) ?? assetCat
                touched.insert(c)
                entries[c]!.found.append("\(a.path)/\(t.name)")
                if let cost = costs[a.path]?.textures.first(where: { $0.name == t.name }) { entries[c]!.gpuBytes += cost.gpuBytes }
            }
            if a.role == .splatterParticles { touched.insert(.bloodSplatter) }
            // The dictionary itself belongs to its role's category even when each of its textures was sorted into a
            // narrower one (pools, splatter, impacts): fxdecal.ytd is the ground-decal dictionary.
            if (f.textures?.isEmpty ?? true) || !entries[assetCat]!.found.contains(where: { $0.hasPrefix(a.path + "/") }) { entries[assetCat]!.found.append(a.path) }
            let changed: Bool? = exported == nil ? nil : (exportedFile(a.path).map { $0.sha256 != f.sha256 } ?? true)
            for c in touched {
                entries[c]!.peakBytes += a.peakBytes / max(1, touched.count)
                if changed == true { entries[c]!.changedByOptimization.append(a.path) }
                let ok = a.validation == .valid
                entries[c]!.structurallyValid = (entries[c]!.structurallyValid ?? true) && ok
                switch a.validation {
                case .notLoaded: entries[c]!.unsupported.append(a.path); entries[c]!.blockers.append("\(a.path): \(a.notes.last ?? "not loaded by the port")")
                case .missing: entries[c]!.blockers.append("\(a.path): \(a.notes.last ?? "missing from the export")")
                case .invalid: entries[c]!.blockers.append("\(a.path): \(a.notes.last ?? "invalid")")
                case .valid, .unknown: break
                }
                if a.installStatus == .mustReplace { entries[c]!.notes.append("\(a.path) loads only if the game already has \(a.gamePath ?? "that file").") }
            }
            // References from effect data: what the effects need by name.
            if a.role == .effectData {
                for r in a.references {
                    let cat = BloodEffectCategory.ofTexture(r, role: .groundDecals) ?? .textureDependencies
                    entries[.textureDependencies]!.required.append(r)
                    if cat != .textureDependencies { entries[cat]!.required.append(r) }
                }
                // Names the data file uses that look like blood texture names but no dictionary of the mod has.
                for tok in Set(f.tokens ?? []) where (tok.contains("decal") || tok.contains("blood") || tok.contains("splat")) && tok.count >= 6
                    && !allTextures.contains(tok) && !tok.contains(".") {
                    entries[.textureDependencies]!.missing.append(tok)
                }
            }
        }
        // Texture dependencies lost in the export are broken references.
        if let ex = exported {
            let after = Set(ex.files.values.flatMap { ($0.textures ?? []).map { $0.name.lowercased() } })
            for r in Set(entries[.textureDependencies]!.required) where allTextures.contains(r) && !after.contains(r) {
                entries[.textureDependencies]!.brokenReferences.append(r)
                entries[.textureDependencies]!.blockers.append("\(r): referenced by the effect data but no longer in the export")
            }
        }
        // Install operations the port leaves out, by category.
        for i in install where i.status == .ignored {
            let name = (i.gamePath as NSString).lastPathComponent.lowercased()
            let cat: BloodEffectCategory = name.hasSuffix(".ypt") ? .particleEffects : name.contains("decal") ? .groundDecals : name.contains("wound") || name.contains("peddamage") ? .bodyWounds : .textureDependencies
            let line = "\(i.operation) \(i.gamePath): \(i.message)"
            if !entries[cat]!.blockers.contains(where: { $0.contains(i.gamePath) }) { entries[cat]!.blockers.append(line) }
            if cat == .particleEffects { entries[.bloodSplatter]!.blockers.append(line) }
        }
        for c in [BloodEffectCategory.bloodSplatter, .particleEffects, .bloodPools] where !entries[c]!.found.isEmpty || !entries[c]!.required.isEmpty {
            entries[c]!.notes.append(BloodChainAnalyzer.particleQualityNote)
        }
        entries[.shaderMaterial]!.notes.append("GTA V resources refer to shaders by hash, and YTD Studio has no verified table of shader names, so shader and material links can't be checked. Textures, alpha and names are checked instead; formats are never changed except opaque DXT5 → DXT1.")
        for k in entries.keys {
            entries[k]!.missing = Array(Set(entries[k]!.missing)).sorted()
            entries[k]!.required = Array(Set(entries[k]!.required)).sorted()
            entries[k]!.blockers = Array(Set(entries[k]!.blockers)).sorted()
            if !entries[k]!.missing.isEmpty { entries[k]!.notes.append("Referenced but not in this mod: the game's own textures must provide them (not an error by itself).") }
        }
        return BloodEffectCategory.allCases.map { entries[$0]! }
    }

    static func markdown(_ entries: [BloodInspectorEntry]) -> String {
        var s = "# Blood Effect Dependency Inspector\n\n"
        for e in entries {
            s += "## \(e.category.rawValue): \(e.status)\n\n"
            if !e.required.isEmpty { s += "- Required (referenced): \(e.required.joined(separator: ", "))\n" }
            if !e.found.isEmpty { s += "- Found: \(e.found.prefix(20).joined(separator: ", "))\n" }
            if !e.missing.isEmpty { s += "- Not in the mod: \(e.missing.joined(separator: ", "))\n" }
            if !e.unsupported.isEmpty { s += "- Not supported by the port: \(e.unsupported.joined(separator: ", "))\n" }
            if !e.brokenReferences.isEmpty { s += "- Broken references: \(e.brokenReferences.joined(separator: ", "))\n" }
            if e.gpuBytes > 0 { s += "- Estimated GPU memory: \(GraphicsBudget.mb(e.gpuBytes)); load peak share \(GraphicsBudget.mb(e.peakBytes))\n" }
            if !e.changedByOptimization.isEmpty { s += "- Changed by optimisation: \(e.changedByOptimization.joined(separator: ", "))\n" }
            if let v = e.structurallyValid { s += "- Structural validation: \(v ? "passed" : "failed")\n" }
            for b in e.blockers { s += "- **Blocks the effect:** \(b)\n" }
            for n in e.notes { s += "- \(n)\n" }
            s += "\n"
        }
        s += "Parser and structural checks only. Not tested in Black Port / the GTA V iOS port.\n"
        return s
    }
}

// MARK: OIV installation preview

/// What installing an OIV would do, before anything is written: read from assembly.xml and the ZIP directory only
/// (no member is extracted, no script runs). Without the game's file index, whether an `add` replaces an existing
/// game file or adds a new one cannot be known, and is reported as such.
struct OIVInstallPreview {
    var name = "", version = "", author = "", packageVersion = "", description = ""
    var fileCount = 0
    var contentBytes: UInt64 = 0
    var operations: [OIVOperation] = []
    var additions: [OIVOperation] { operations.filter { $0.action == .add } }
    var deletions: [OIVOperation] { operations.filter { $0.action == .delete } }
    var textEdits: [OIVOperation] { operations.filter { $0.action == .textAppend } }
    var unsupported: [OIVOperation] = []
    var conflicts: [String] = []
    var missingSources: [String] = []
    /// Game archives the package edits (they must exist in the game unless the package creates them).
    var requiredArchives: [String] = []
    var plan: [OIVInstallItem] = []
    var replacements: Int { plan.filter { $0.status == .mustReplace }.count }
    var ignoredByPort: Int { plan.filter { $0.status == .ignored }.count }
    var gameIndexUsed = false
    /// Storage: the package's content uncompressed plus a rebuilt copy of the largest member (exports are written
    /// next to the original). Archive sizes inside the game are unknown without the game files.
    var estimatedStorageBytes: UInt64 = 0
    /// Processing memory: the largest single member's estimate from the shared memory controller.
    var estimatedPeakMemory: UInt64 = 0
    var largestMember = ""

    var canInstallCompletely: Bool { unsupported.isEmpty && missingSources.isEmpty }

    static func make(_ url: URL, index: PortGameIndex? = nil) throws -> OIVInstallPreview {
        let (pkg, zip) = try OIVPackage.open(url)
        var p = OIVInstallPreview()
        p.name = pkg.name; p.version = pkg.version; p.author = pkg.author; p.packageVersion = pkg.packageVersion; p.description = pkg.description
        let content = zip.entries.filter { !$0.isDirectory && $0.path.lowercased().hasPrefix("content/") }
        p.fileCount = content.count
        p.contentBytes = content.reduce(0) { $0 + $1.uncompressedSize }
        p.operations = pkg.operations
        p.unsupported = pkg.unsupported
        p.conflicts = pkg.conflicts.keys.sorted()
        p.missingSources = pkg.missingSources().map { $0.source ?? $0.displayTarget }
        p.requiredArchives = Array(Set(pkg.operations.compactMap { $0.archiveChain.first }).subtracting(pkg.archivesCreatedIfMissing)).sorted()
        p.plan = PortOIVResolver.plan(pkg, index: index)
        p.gameIndexUsed = index != nil
        var peak: UInt64 = 0
        for e in content {
            let est: OperationEstimate
            switch ModFileCategory.classify(e.path) {
            case .archive, .package: est = .streamed(e.path, chunk: 8 << 20)
            case .audio: est = AudioOptimizer.memoryEstimate(bytes: Int(e.uncompressedSize), label: e.path)
            default: est = OperationEstimate(label: e.path, peakBytes: min(e.uncompressedSize, 256 << 20) * 7)   // inflated resource × ~7 (see maxInMemoryResourceBytes)
            }
            let need = est.chunked ? est.chunkPeak : est.peakBytes
            if need > peak { peak = need; p.largestMember = e.path }
        }
        p.estimatedPeakMemory = peak
        p.estimatedStorageBytes = p.contentBytes + (content.map(\.uncompressedSize).max() ?? 0)
        return p
    }

    var markdown: String {
        var s = "# OIV installation preview: \(name.isEmpty ? "(unnamed)" : name)\n\n"
        s += "- Version: \(version.isEmpty ? "not stated" : version) • Author: \(author.isEmpty ? "not stated" : author) • Package format: \(packageVersion.isEmpty ? "?" : packageVersion)\n"
        s += "- Files in content/: \(fileCount) (\(GraphicsBudget.mb(Int(min(contentBytes, UInt64(Int.max)))))\n"
        s += "- Operations: \(additions.count) add, \(deletions.count) delete, \(textEdits.count) text edit, \(unsupported.count) unsupported\n"
        s += "- Replacements of existing game files: \(gameIndexUsed ? "\(replacements)" : "unknown without the game's file index")\n"
        s += "- Left out by the iOS port: \(ignoredByPort)\n"
        s += "- Estimated storage: \(GraphicsBudget.mb(Int(min(estimatedStorageBytes, UInt64(Int.max))))) • estimated processing memory: \(GraphicsBudget.mb(Int(min(estimatedPeakMemory, UInt64(Int.max))))) (largest: \(largestMember))\n"
        if !requiredArchives.isEmpty { s += "- Game archives it edits (must exist): " + requiredArchives.joined(separator: ", ") + "\n" }
        if !conflicts.isEmpty { s += "\n## Conflicts (same target written twice)\n" + conflicts.map { "- " + $0 }.joined(separator: "\n") + "\n" }
        if !missingSources.isEmpty { s += "\n## Missing content files\n" + missingSources.map { "- " + $0 }.joined(separator: "\n") + "\n" }
        if !unsupported.isEmpty { s += "\n## Unsupported operations\n" + unsupported.map { "- \($0.displayTarget): \($0.detail)" }.joined(separator: "\n") + "\n" }
        s += "\n## Install plan\n" + plan.map { "- \($0.operation) \($0.gamePath): \($0.status.rawValue) — \($0.message)" }.joined(separator: "\n") + "\n"
        s += "\nEstimates from the package directory; nothing was installed or tested in the game.\n"
        return s
    }
}

// MARK: Processing manifest

enum ProcessingManifest {
    /// Every file the engine saw, with what happened to it: nothing is skipped silently.
    static func markdown(_ r: UniversalModEngine.OptimizeResult, title: String) -> String {
        var s = "# Processing manifest: \(title)\n\n"
        s += "Input \(r.inputBytes) bytes → output \(r.outputBytes) bytes. \(r.items.count) file(s).\n\n"
        s += "| File | Type | Result | Method | Before | After | Notes |\n|---|---|---|---|---|---|---|\n"
        for i in r.items {
            let notes = i.notes.joined(separator: "; ").replacingOccurrences(of: "|", with: "/")
            s += "| \(String(repeating: "  ", count: i.depth))\(i.path) | \(i.category.rawValue) | \(i.status.rawValue) | \(i.method.isEmpty ? "—" : i.method) | \(i.bytesBefore) | \(i.bytesAfter) | \(notes) |\n"
        }
        s += "\nLevels: imported → parsed → modified → rebuilt → archive validated → runtime estimate. "
        s += "\"Tested in Black Port\" and \"confirmed working in Black Port\" are never set by YTD Studio.\n"
        return s
    }
}
