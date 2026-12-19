import Foundation

// Black Port compatibility validator, sound-mod dependency checks and the Mods-folder package.
//
// Where files go, from the GTA V iOS port's published guide and source (MIT, read from the public fork
// HoopersSkyy/gta5-ios-port v1.4.3; nothing copied, facts re-implemented):
//   docs/MODS.md          "put the files in the app's Mods folder yourself, using the same folder names as on PC";
//                         each mod gets its own folder in Mods; .oiv files (or their unpacked folder) go in Mods as
//                         they are; PC audio archives go under x64/audio/sfx/; audio_rel.rpf from a newer PC version
//                         is untested; replacing a file inside an archive inside another archive and adding a new file
//                         to one of the game's archives are "Not yet"; settings files the game has in several places
//                         are left to you.
//   NativeAssets.m        the first folder of Mods that isn't a game location is the mod's own folder.
//   NativeOIV.m           packages are found anywhere under Mods (a .oiv file, or assembly.xml next to content/).
//   EngineHost.c          scripts (.asi) load from the top of Mods or the top of a mod's own folder.
//   CHANGELOG.md v1.4.2   add-on cars with their own engine sounds (.rel) load instead of stopping at
//                         "Failed to find …_game.dat151" (they stopped the game in v1.4.1).
// The Mods folder belongs to the port's app: YTD Studio can't write there. The package is saved through Files
// and you move its folder into "GTA V Port › Mods" (or install it from the port's Settings › Mods). Nothing here
// was run on the port: "Compatible" means the structure and the rules above check out, not that it was tested in the game.

enum BlackPortStatus: String, Codable, CaseIterable, Identifiable {
    case compatible = "Compatible"
    case afterOptimization = "Compatible after optimization"
    case afterConversion = "Compatible after conversion"
    case partial = "Partially compatible"
    case unsupported = "Unsupported by Black Port"
    case manual = "Requires manual installation"
    case unverifiable = "Cannot be verified"
    var id: String { rawValue }
    /// Files with these statuses can go into the package as they are or after YTD Studio's own fixes.
    var installable: Bool { [.compatible, .afterOptimization, .afterConversion, .unverifiable].contains(self) }
}

struct BlackPortFileVerdict: Codable, Identifiable {
    var id: String { path }
    /// Path inside the mod as staged (ZIP/OIV members, folder files).
    let path: String
    /// Where it goes, relative to the port's Mods folder (nil: not installed).
    var destination: String?
    /// What the file is.
    let kind: String
    var status: BlackPortStatus
    var reasons: [String]
    /// Left out on purpose (PC-only files the port manages itself, documentation): not counted in the overall status.
    var leftOut = false
    /// Path inside the dlc.rpf YTD Studio builds for an unpacked add-on pack (destination is that dlc.rpf).
    var packInner: String? = nil
    /// The archive header is fixed in the package (NONE → OPEN, "RPF7" → "7FPR").
    var fixHeader = false
}

struct BlackPortAudioCheck: Codable, Identifiable {
    var id: String { path + "|" + message }
    let path: String
    let message: String
    let ok: Bool
}

struct BlackPortCompatibilityReport: Codable {
    var name: String
    var modFolder: String
    var files: [BlackPortFileVerdict] = []
    var audio: [BlackPortAudioCheck] = []
    var categories: [String] = []
    var usedGameIndex = false
    var counted: [BlackPortFileVerdict] { files.filter { !$0.leftOut } }

    /// The mod as a whole. Every file compatible → Compatible; some files unsupported → Partially compatible
    /// (all → Unsupported); a file only you can place → Requires manual installation; then Cannot be verified; then
    /// the conversions/optimisations YTD Studio would make.
    var overall: BlackPortStatus {
        let s = counted.map(\.status)
        guard !s.isEmpty else { return .unverifiable }
        if s.allSatisfy({ $0 == .unsupported }) { return .unsupported }
        if s.contains(.unsupported) || s.contains(.partial) { return .partial }
        if s.contains(.manual) { return .manual }
        if s.contains(.unverifiable) { return .unverifiable }
        if s.contains(.afterConversion) { return .afterConversion }
        if s.contains(.afterOptimization) { return .afterOptimization }
        return .compatible
    }
    func count(_ st: BlackPortStatus) -> Int { counted.filter { $0.status == st }.count }

    static func line(_ v: BlackPortFileVerdict) -> String {
        let dest: String = v.destination.map { " → `Mods/" + $0 + "`" } ?? ""
        return "- `" + v.path + "`" + dest + " (" + v.kind + "): " + v.reasons.joined(separator: " ")
    }

    var markdown: String {
        var s = "# Black Port compatibility: \(name)\n\nOverall: **\(overall.rawValue)** • mod folder `Mods/\(modFolder)/`"
        if !categories.isEmpty { s += " • " + categories.joined(separator: ", ") }
        s += "\n\n" + (usedGameIndex ? "Checked against the port's game file index.\n\n" : "No game file index imported: replacements inside archives can't be confirmed.\n\n")
        for st in BlackPortStatus.allCases {
            let f = files.filter { $0.status == st && !$0.leftOut }
            guard !f.isEmpty else { continue }
            let lines: [String] = f.map { Self.line($0) }
            s += "## \(st.rawValue) (\(f.count))\n\n" + lines.joined(separator: "\n") + "\n\n"
        }
        let left = files.filter(\.leftOut)
        if !left.isEmpty { s += "## Left out\n\n" + left.map { "- `\($0.path)`: " + $0.reasons.joined(separator: " ") }.joined(separator: "\n") + "\n\n" }
        if !audio.isEmpty { s += "## Sound\n\n" + audio.map { "- \($0.ok ? "✓" : "⚠️") `\($0.path)`: \($0.message)" }.joined(separator: "\n") + "\n\n" }
        s += "Structure and rules checked from the port's published guide and source. Not tested in the game.\n"
        return s
    }
}

enum BlackPortCompatibilityValidator {
    static let documentation: Set<String> = ["txt", "md", "pdf", "png", "jpg", "jpeg", "gif", "webp", "url", "html", "htm", "rtf", "doc", "docx", "nfo"]
    static let resourceTypes: Set<String> = ["ytd", "yft", "ydr", "ydd", "ypt", "ybn", "ycd", "ymap", "ytyp", "ymt", "ynv", "ynd", "ymf"]
    static let dataTypes: Set<String> = ["meta", "xml", "dat", "ide", "ipl", "gxt2", "fxc", "rel", "nametable", "ini", "cfg", "json"]

    /// A mod folder name: the package name without its extension, made safe for a file name.
    static func modFolderName(_ input: URL) -> String {
        let base = (input.lastPathComponent as NSString).deletingPathExtension
        let cleaned = base.map { "/\\:*?\"<>|".contains($0) ? "_" : $0 }
        let s = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? "Mod" : s
    }

    /// Validates a mod (file, folder, .zip or .oiv) against the port's install rules. `estimate` (from the Black Port
    /// screen) and `fileRule` add the per-file graphics limit; `index` confirms replacements inside archives.
    static func validate(_ input: URL, index: PortGameIndex? = nil, estimate: ModRuntimeEstimate? = nil,
                         fileRule: PortFileMemoryRule = PortFileMemoryRule(), cancel: CancelFlag = CancelFlag()) throws -> BlackPortCompatibilityReport {
        let scoped = input.startAccessingSecurityScopedResource()
        defer { if scoped { input.stopAccessingSecurityScopedResource() } }
        let ext = input.pathExtension.lowercased()
        let port = try IOSPortCompatibility.check(input, cancel: cancel)
        var report = BlackPortCompatibilityReport(name: input.lastPathComponent, modFolder: modFolderName(input))
        report.usedGameIndex = index != nil
        let work = try StudioFiles.makeWorkDirectory("YTDStudio-BlackPortCheck")
        defer { StudioFiles.finishWorkDirectory(work) }
        var notes: [String] = []
        let staged = try UniversalModEngine.stage(input, work: work, options: UniversalModEngine.Options(), cancel: cancel, progress: { _ in }, notes: &notes)
        var cats = Set<String>()
        for f in staged { for c in GTAModCategory.classify(f.path) { cats.insert(c.rawValue) } }
        report.categories = cats.sorted()

        if ext == "oiv" {
            report.files = oivVerdicts(input, port: port, index: index)
        } else {
            let isUnpackedOIV = staged.contains { ($0.path as NSString).lastPathComponent.lowercased() == "assembly.xml" }
            let packs = unpackedPackRoots(staged)
            for f in staged {
                if cancel.isSet { throw ZipError.cancelled }
                report.files.append(verdict(f, port: port, index: index, estimate: estimate, fileRule: fileRule, unpackedOIV: isUnpackedOIV, packRoots: packs))
            }
        }
        report.audio = audioChecks(staged)
        // A sound definition that names a missing file makes the sound fail even when every file is "compatible".
        for a in report.audio where !a.ok {
            if let i = report.files.firstIndex(where: { $0.path == a.path }) {
                report.files[i].reasons.append(a.message)
                if [.compatible, .afterOptimization, .afterConversion].contains(report.files[i].status) { report.files[i].status = .unverifiable }
            }
        }
        return report
    }

    static func oivVerdicts(_ input: URL, port: IOSPortReport, index: PortGameIndex?) -> [BlackPortFileVerdict] {
        var v = BlackPortFileVerdict(path: input.lastPathComponent, destination: modFolderName(input) + "/" + input.lastPathComponent,
                                     kind: "OpenIV package", status: .compatible,
                                     reasons: ["The port installs .oiv packages itself, the way OpenIV would."])
        let stops = port.findings.filter { $0.level == .stops }
        if stops.contains(where: { $0.fix == .none }) { v.status = .unsupported; v.reasons += stops.filter { $0.fix == .none }.map(\.message) }
        else if !stops.isEmpty { v.status = .afterConversion; v.reasons += stops.map(\.message) }
        var out = [v]
        guard let (pkg, _) = try? OIVPackage.open(input) else {
            out[0].status = .unsupported; out[0].reasons.append("The package doesn't open as an .oiv.")
            return out
        }
        for i in PortOIVResolver.plan(pkg, index: index) {
            let status: BlackPortStatus
            switch i.status {
            case .loads: status = port.oversized.keys.contains { $0.lowercased() == i.contentPath?.lowercased() } ? .afterOptimization : .compatible
            case .mustReplace: status = .unverifiable
            case .ignored: status = .unsupported
            }
            var reasons = [i.message.isEmpty ? "Installed by the port's .oiv installer." : i.message]
            if status == .unverifiable { reasons.append("Import the port's game file index to confirm that the game has this file.") }
            if status == .afterOptimization { reasons.append("16 MB or more inside an archive: Black Port ▸ Optimise brings it under the limit.") }
            out.append(BlackPortFileVerdict(path: "\(i.operation) \(i.gamePath)", destination: nil, kind: "OIV operation", status: status, reasons: reasons))
        }
        return out
    }

    static func kind(_ name: String) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "ytd": return "texture dictionary"
        case "yft", "ydr", "ydd": return "model"
        case "ypt": return "particle dictionary"
        case "awc": return "audio container"
        case "rel": return "sound definitions"
        case "rpf": return "archive"
        case "asi": return "Script Hook V script"
        case "oiv": return "OpenIV package"
        case "dll": return "Windows library"
        case "ybn", "ynv", "ynd": return "collision / navigation"
        case "ycd": return "animations"
        case "ymap", "ytyp": return "map placement"
        case "meta", "xml", "dat", "ini", "cfg": return "data file"
        default: return ext.isEmpty ? "file" : "." + ext + " file"
        }
    }

    /// Unpacked add-on packs: folders under x64/dlcpacks/<pack>/ (or …/<pack>/dlc.rpf/ unpacked) holding the pack's
    /// setup2.xml. Only those are packed: a path into the game's own packs (no setup2.xml in the mod) is a replacement.
    /// Returns the lower-cased staged prefix of each pack root (ending in "/").
    static func unpackedPackRoots(_ staged: [UniversalModEngine.StagedFile]) -> Set<String> {
        var roots = Set<String>()
        for f in staged where (f.path.lowercased() as NSString).lastPathComponent == "setup2.xml" {
            let dir = (f.path.lowercased() as NSString).deletingLastPathComponent
            if dir.range(of: "(^|/)x64/dlcpacks/[^/]+(/dlc\\.rpf)?$", options: .regularExpression) != nil { roots.insert(dir + "/") }
        }
        return roots
    }

    static func verdict(_ f: UniversalModEngine.StagedFile, port: IOSPortReport, index: PortGameIndex?, estimate: ModRuntimeEstimate?,
                        fileRule: PortFileMemoryRule, unpackedOIV: Bool, packRoots: Set<String> = []) -> BlackPortFileVerdict {
        let lower = f.path.lowercased(), name = (lower as NSString).lastPathComponent, ext = (name as NSString).pathExtension
        let folder = modFolderName(URL(fileURLWithPath: port.name))
        var v = BlackPortFileVerdict(path: f.path, destination: nil, kind: kind(name), status: .compatible, reasons: [])
        let mine = port.findings.filter { $0.path == f.path || $0.path.hasPrefix(f.path + "/") || $0.path.hasPrefix(f.path + " ▸ ") }
        if documentation.contains(ext) || name == ".ds_store" {
            v.leftOut = true; v.reasons = ["Documentation or image: not part of the install."]; return v
        }
        if let u = mine.first(where: { $0.level == .unsupported }) { v.status = .unsupported; v.reasons = [u.message]; return v }
        if let n = mine.first(where: { $0.level == .notNeeded }), ext != "asi" || IOSPortRules.loaderFiles.contains(name) {
            v.leftOut = true; v.status = .unsupported; v.reasons = ["Not needed on Black Port: " + n.message]; return v
        }
        if let n = mine.first(where: { $0.level == .notNeeded }) {               // PC limit adjuster .asi
            v.leftOut = true; v.status = .unsupported; v.reasons = [n.message]; return v
        }
        // Unpacked OpenIV package: the folder goes in as it is.
        if unpackedOIV {
            v.destination = folder + "/" + f.path
            v.reasons = ["Part of an unpacked OpenIV package (assembly.xml + content/): the port installs it as OpenIV would."]
            return finish(v, mine)
        }
        if ext == "oiv" {
            v.destination = folder + "/" + (f.path as NSString).lastPathComponent
            v.reasons = ["The port installs .oiv packages found anywhere in Mods."]
            if mine.contains(where: { $0.level == .ignored }) { v.status = .partial; v.reasons += mine.filter { $0.level == .ignored }.map(\.message) }
            return finish(v, mine)
        }
        if ext == "asi" || (ext == "ini" && IOSPortRules.gamePath(f.path) == nil) {
            v.destination = folder + "/" + (f.path as NSString).lastPathComponent
            v.status = .unverifiable
            v.reasons = [ext == "asi" ? "Script Hook V scripts run in the port's interpreter from the top of a mod's folder; features that write the PC game's memory stay off. Whether this script works can only be seen in the game."
                                      : "Settings next to a script: placed at the top of the mod's folder, where the port's scripts read them."]
            return finish(v, mine)
        }
        // Game path from the mod's own folders, else from the port's game file index (unique name only).
        var game = IOSPortRules.gamePath(f.path)
        var keepPath = game.map { _ in Self.pathFromGameLocation(f.path) }
        if game == nil, let index {
            let hits = index.paths.filter { ($0 as NSString).lastPathComponent == name }
            if hits.count == 1, let h = hits.first { game = h; keepPath = h; v.reasons.append("Placed by the game's file index (\(h)).") }
            else if hits.count > 1 {
                v.status = .manual
                v.reasons = ["The game has \(hits.count) files named \(name) (\(hits.sorted().prefix(3).joined(separator: ", "))…); the mod doesn't say which one it replaces. Put it in by hand at the path its readme gives."]
                return v
            }
        }
        guard let gamePath = game, let rel = keepPath else {
            v.status = resourceTypes.contains(ext) || dataTypes.contains(ext) || ext == "awc" ? .manual : .unverifiable
            v.reasons = v.status == .manual
                ? ["No game folder in the mod (and no unique match in a game file index): the port's installer places loose car and skin files from the index it records after one launch; otherwise put it at the path its readme gives."]
                : ["Unknown file type with no game path: the port wouldn't know where it goes."]
            return v
        }
        // A file of an unpacked add-on pack goes into the dlc.rpf YTD Studio builds for it.
        if let root = packRoots.first(where: { lower.hasPrefix($0) }) {
            let inner = String(f.path.dropFirst(root.count))
            let packDir = (root.hasSuffix("/dlc.rpf/") ? String(root.dropLast("/dlc.rpf/".count)) : String(root.dropLast()))
            let pack = (packDir as NSString).lastPathComponent
            v.destination = folder + "/update/x64/dlcpacks/" + pack + "/dlc.rpf"
            v.packInner = inner
            v.status = .afterConversion
            v.reasons = ["Part of the unpacked add-on pack \(pack): the port adds dlc.rpf packs, so YTD Studio packs this folder into dlc.rpf (with the OPEN header the port reads) as \(inner). Add-on sounds (.rel) load from port v1.4.2."]
            return finish(v, mine)
        }
        v.destination = folder + "/" + rel
        let lg = gamePath.lowercased()
        let levels = lg.components(separatedBy: ".rpf/").count - 1
        if levels >= 2 || index?.isNested(lg) == true {
            v.status = .unsupported
            v.reasons.append("Inside an archive within an archive (\(gamePath)): the port can't replace those yet.")
            return v
        }
        if lg.hasPrefix("x64/audio/sfx/") && ext == "rpf" {
            v.reasons.append("Whole audio archive under x64/audio/sfx/: the port's guide documents this (files in Mods aren't size-checked).")
        } else if name == "audio_rel.rpf" {
            v.status = .unverifiable
            v.reasons.append("audio_rel.rpf (sound definitions) from another PC version is untested by the port: it may not match its game version.")
        } else if lg.contains("dlcpacks/") && name == "dlc.rpf" {
            v.reasons.append("Add-on pack: the port adds every dlc.rpf in Mods to its pack list (dlclist.xml not needed). Add-on sounds (.rel) load from port v1.4.2; v1.4.1 stopped at \"Failed to find …_game.dat151\".")
        } else if levels == 1 {
            if let index {
                if index.contains(lg) { v.reasons.append("Replaces \(gamePath) (in the game's file index).") }
                else {
                    v.status = .unsupported
                    v.reasons.append("\(gamePath) isn't in the game's file index: adding a new file to one of the game's archives isn't supported yet (replacements are).")
                    return v
                }
            } else {
                v.status = .unverifiable
                v.reasons.append("Replaces a file inside \(((gamePath as NSString).deletingLastPathComponent as NSString).lastPathComponent): the port only replaces files the game has. Import its game file index to confirm.")
            }
        } else {
            v.reasons.append("Loose game file \(gamePath): replaced as a whole.")
        }
        // Per-file graphics limit learned from the port.
        if let limit = fileRule.targetBytes, let e = estimate,
           let fc = e.files.first(where: { $0.path.lowercased() == lower || $0.path.lowercased().hasSuffix("/" + lower) || lower.hasSuffix($0.path.lowercased()) }),
           fc.graphicsFigure > limit {
            // The next step is the optimisation, whatever else can't be confirmed (those reasons stay listed).
            if [.compatible, .unverifiable].contains(v.status) { v.status = .afterOptimization }
            v.reasons.append("Graphics \(GraphicsBudget.mb(fc.graphicsFigure)) is over the per-file limit \(GraphicsBudget.mb(limit)) learned from the port's refusal: Black Port ▸ Optimise reduces it.")
        }
        return finish(v, mine)
    }

    /// The mod's path from its first game location on (the mod's own top folder dropped), as the port reads it.
    static func pathFromGameLocation(_ path: String) -> String {
        var parts = path.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init)
        if parts.count > 1, !IOSPortRules.isGameLocation(parts[0]) { parts.removeFirst() }
        if parts.first?.lowercased() == "mods" { parts.removeFirst() }
        return parts.joined(separator: "/")
    }

    /// Port findings on the file: stops (fixable → after conversion, else unsupported), oversized → after optimisation.
    static func finish(_ v0: BlackPortFileVerdict, _ mine: [IOSPortFinding]) -> BlackPortFileVerdict {
        var v = v0
        for m in mine {
            switch m.level {
            case .stops:
                if m.fix == .markOpen || m.fix == .gameMagic { v.fixHeader = true }
                if m.fix == .none { v.status = .unsupported } else if v.status != .unsupported { v.status = .afterConversion }
                v.reasons.append(m.message + (m.fix == .none ? "" : " YTD Studio fixes this in the export."))
            case .ignored:
                if m.fix == .shrinkResource { if [.compatible, .unverifiable].contains(v.status) { v.status = .afterOptimization } }
                else if v.status != .unsupported { v.status = .partial }
                v.reasons.append(m.message)
            case .note: v.reasons.append(m.message)
            default: break
            }
        }
        return v
    }

    // MARK: Sound

    /// AWC containers parse (or are identified as encrypted); content.xml / setup2.xml audio entries name files the mod
    /// has; vehicle sound definitions come as the usual pair. Hashes inside .rel files are not resolved.
    static func audioChecks(_ staged: [UniversalModEngine.StagedFile]) -> [BlackPortAudioCheck] {
        var out: [BlackPortAudioCheck] = []
        let names = Set(staged.map { ($0.path.lowercased() as NSString).lastPathComponent })
        for f in staged {
            let lower = f.path.lowercased(), name = (lower as NSString).lastPathComponent
            if name.hasSuffix(".awc") {
                let size = StudioFiles.size(f.url)
                guard size > 0, size <= 64 << 20, let d = try? Data(contentsOf: f.url) else {
                    out.append(.init(path: f.path, message: size > 64 << 20 ? "Larger than 64 MB: not opened here." : "Couldn't be read.", ok: size > 64 << 20)); continue
                }
                do {
                    let c = try AWCContainer.parse(d)
                    out.append(.init(path: f.path, message: "AWC v\(c.version), \(c.streams.count) stream(s): the container structure is valid.", ok: true))
                } catch let e as AWCContainer.ParseError {
                    switch e {
                    case .encrypted: out.append(.init(path: f.path, message: "Encrypted with the game's key (as the game's own files are): structure can't be checked here; the game reads it like its own.", ok: true))
                    case .bigEndian: out.append(.init(path: f.path, message: "Console (big-endian) AWC: the PC game and the port read little-endian files.", ok: false))
                    case .damaged(let w): out.append(.init(path: f.path, message: "Not a valid AWC (\(w)): the sound won't play.", ok: false))
                    }
                } catch { out.append(.init(path: f.path, message: "Not a valid AWC: \(error)", ok: false)) }
            }
            if name.hasSuffix("_game.dat151.rel") {
                let stem = String(name.dropLast("_game.dat151.rel".count))
                let pair = stem + "_sounds.dat54.rel"
                out.append(.init(path: f.path, message: names.contains(pair) ? "Vehicle sound definitions with \(pair)." : "\(pair) isn't in the mod: add-on vehicle sounds usually ship game.dat151 and sounds.dat54 together; without it the sounds it names can be missing.", ok: names.contains(pair)))
            }
            if name == "content.xml" || name == "setup2.xml", StudioFiles.size(f.url) < 4 << 20, let text = try? String(contentsOf: f.url, encoding: .utf8) {
                for ref in audioReferences(text) {
                    let leaf = ((ref as NSString).lastPathComponent).lowercased()
                    let folderRef = !leaf.contains(".")
                    // dlc_x:/%PLATFORM%/audio/sfx/dlc_x is a folder of .awc files; ".rel" names are given without the extension.
                    // "…/audio/config/x_game.dat" is shipped as x_game.dat151.rel (the type number and .rel are added).
                    let present = folderRef ? staged.contains { $0.path.lowercased().contains("/" + leaf + "/") }
                                            : names.contains { $0 == leaf || ($0.hasPrefix(leaf) && $0.hasSuffix(".rel")) }
                    out.append(.init(path: f.path, message: present ? "Audio entry \(ref) is in the mod." : "Audio entry \(ref) isn't in the mod: the pack names a sound file it doesn't contain (inside dlc.rpf it can't be checked unless the pack is unpacked).", ok: present))
                }
            }
        }
        return out
    }

    /// `<filename>` values that point into an audio folder (content.xml of a DLC pack).
    static func audioReferences(_ xml: String) -> [String] {
        guard let re = try? NSRegularExpression(pattern: "<filename>\\s*([^<]+?)\\s*</filename>", options: .caseInsensitive) else { return [] }
        return re.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)).compactMap { m in
            Range(m.range(at: 1), in: xml).map { String(xml[$0]) }
        }.filter { $0.lowercased().contains("/audio/") }
    }
}

// MARK: Mods-folder package

struct BlackPortPackage {
    var url: URL
    var report: BlackPortCompatibilityReport
    /// Destination (inside the package) → source path in the mod.
    var entries: [(destination: String, source: String)] = []
    var validation: [String] = []
    var validationIssues: [String] = []
    var valid: Bool { validationIssues.isEmpty && !entries.isEmpty }
}

enum BlackPortPackager {
    /// Builds "<mod> (Black Port Mods).zip" with one top folder, `<mod>/`, holding every installable file at the
    /// path the port reads (see the rules at the top of this file). Files that are unsupported, left out or need
    /// manual placement stay out and are listed in the report. The package is re-opened and checked file by file
    /// (path rules, duplicates, SHA-256 against the source) before it is returned; the input is never changed.
    static func build(_ input: URL, outputDirectory: URL, report: BlackPortCompatibilityReport, cancel: CancelFlag = CancelFlag()) throws -> BlackPortPackage {
        let scoped = input.startAccessingSecurityScopedResource()
        defer { if scoped { input.stopAccessingSecurityScopedResource() } }
        let work = try StudioFiles.makeWorkDirectory("YTDStudio-BlackPortPackage")
        defer { StudioFiles.finishWorkDirectory(work) }
        var notes: [String] = []
        let staged: [UniversalModEngine.StagedFile]
        if input.pathExtension.lowercased() == "oiv" {
            staged = [UniversalModEngine.StagedFile(path: input.lastPathComponent, url: input)]
        } else {
            staged = try UniversalModEngine.stage(input, work: work, options: UniversalModEngine.Options(), cancel: cancel, progress: { _ in }, notes: &notes)
        }
        let byPath = Dictionary(staged.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let out = StudioFiles.uniqueURL(in: outputDirectory, name: report.modFolder + " (Black Port Mods).zip")
        var pkg = BlackPortPackage(url: out, report: report)
        var seen = Set<String>()
        let writer = try ZipArchiveWriter(creating: out)
        var hashes: [String: String] = [:]
        var packs: [String: [RPF7WriteFile]] = [:]
        for v in report.files where !v.leftOut && v.status.installable {
            if cancel.isSet { throw ZipError.cancelled }
            guard let dest = v.destination, let src = byPath[v.path] else { continue }
            if let inner = v.packInner { packs[dest, default: []].append(RPF7WriteFile(path: inner, sourceURL: src.url)); continue }
            guard StudioFiles.isSafeRelativePath(dest), seen.insert(dest.lowercased()).inserted else {
                pkg.validationIssues.append("\(dest): duplicate or unsafe destination; \(v.path) left out."); continue
            }
            if v.status == .afterOptimization || (v.status == .afterConversion && !v.fixHeader) {
                pkg.validationIssues.append("\(v.path): still needs Black Port ▸ Optimise (or iOS port ▸ Make port-ready) before it loads (\(v.reasons.last ?? "")); package the optimised export instead.")
            }
            var file = src.url
            if v.fixHeader {
                // The fix goes on a copy; the mod's own file is never changed.
                let copy = work.appendingPathComponent("fixed-\(UUID().uuidString).rpf")
                try FileManager.default.copyItem(at: src.url, to: copy)
                let changed = try IOSPortCompatibility.markOpen(copy, label: (v.path as NSString).lastPathComponent)
                pkg.validation.append("\(v.path): header fixed (\(changed.joined(separator: ", ")))")
                file = copy
            }
            let added = file
            try studioAutoreleasepool { try writer.add(path: dest, file: added) }
            hashes[dest] = try StudioHash.sha256Hex(of: added)
            pkg.entries.append((dest, v.path))
        }
        for (dest, files) in packs.sorted(by: { $0.key < $1.key }) {
            guard StudioFiles.isSafeRelativePath(dest), seen.insert(dest.lowercased()).inserted else {
                pkg.validationIssues.append("\(dest): duplicate destination (the mod also ships this dlc.rpf); the unpacked folder was left out."); continue
            }
            let rpf = work.appendingPathComponent("pack-\(UUID().uuidString).rpf")
            try RPF7ArchiveWriter.write(files: files, to: rpf)
            _ = try IOSPortCompatibility.markOpen(rpf, label: dest)
            // Re-read the archive: every file of the folder, and nothing the port stops on.
            let listed = Set(try RPF7ArchiveReader(url: rpf).entries.filter { $0.kind != .directory }.map { $0.path.lowercased() })
            let wanted = Set(files.map { $0.path.lowercased() })
            if !wanted.isSubset(of: listed) { pkg.validationIssues.append("\(dest): the built archive is missing \(wanted.subtracting(listed).sorted().prefix(3).joined(separator: ", ")).") }
            let check = try IOSPortCompatibility.check(rpf)
            if !check.problems.isEmpty { pkg.validationIssues.append("\(dest): " + check.problems.map(\.message).joined(separator: " ")) }
            pkg.validation.append("\(dest): \(files.count) file(s) packed into dlc.rpf (OPEN header) and re-read.")
            try writer.add(path: dest, file: rpf, compress: true)
            hashes[dest] = try StudioHash.sha256Hex(of: rpf)
            pkg.entries.append((dest, "\(files.count) file(s) of an unpacked add-on pack"))
        }
        _ = try writer.finish()
        try verify(&pkg, hashes: hashes, folder: report.modFolder, work: work)
        return pkg
    }

    /// Re-opens the package: one top folder, every destination a path the port reads, contents identical to the source.
    static func verify(_ pkg: inout BlackPortPackage, hashes: [String: String], folder: String, work: URL) throws {
        let zip = try ZipArchiveReader(url: pkg.url)
        let files = zip.entries.filter { !$0.isDirectory }
        if files.count != pkg.entries.count { pkg.validationIssues.append("The package holds \(files.count) file(s), \(pkg.entries.count) were written.") }
        let check = work.appendingPathComponent("verify", isDirectory: true)
        for e in files {
            let parts = e.path.split(separator: "/").map(String.init)
            guard parts.count >= 2, parts[0] == folder else { pkg.validationIssues.append("\(e.path): not inside the mod folder \(folder)/."); continue }
            let inner = parts.dropFirst().joined(separator: "/"), lower = inner.lowercased(), ext = (lower as NSString).pathExtension
            let topLevel = parts.count == 2
            let placed = IOSPortRules.gamePath(inner) != nil || lower.hasPrefix("content/") || lower == "assembly.xml"
                || (topLevel && ["oiv", "asi", "ini"].contains(ext))
            if !placed { pkg.validationIssues.append("\(e.path): the port wouldn't find a game location in this path.") }
            let tmp = check.appendingPathComponent(UUID().uuidString)
            try zip.extract(e, to: tmp)
            let h = try StudioHash.sha256Hex(of: tmp)
            try? FileManager.default.removeItem(at: tmp)
            if hashes[e.path] != h { pkg.validationIssues.append("\(e.path): contents differ from the source.") }
        }
        pkg.validation.append("Re-opened \(files.count) file(s): one top folder \(folder)/, every path one the port reads, SHA-256 identical to what was written (the mod's files, header-fixed copies and built packs).")
    }

    static func instructions(_ pkg: BlackPortPackage) -> String {
        """
        Save the package to Files, open it there (Files unpacks it into a folder named \(pkg.report.modFolder)) and move that folder into On My iPhone › GTA V Port › Mods. Close the game completely and start it again: mods are read when it starts. YTD Studio can't write into the port's own folder.
        Left out (listed in the report): \(pkg.report.files.filter { $0.leftOut || !$0.status.installable }.count) file(s).
        """
    }
}
