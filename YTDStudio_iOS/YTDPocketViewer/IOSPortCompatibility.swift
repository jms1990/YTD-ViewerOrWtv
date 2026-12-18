import Foundation

/// What the GTA V iOS port ("gta5-ios-port") accepts from a mod.
///
/// Every rule here is taken from the port's own published source (MIT licence, "GTA V iOS port contributors"),
/// read from the public forks HoopersSkyy/gta5-ios-port and Amiruddin9/gta5-ios-port:
///   - app/Source/NativeAssets.m: resource version table (pgResourceVersions), the RPF table walk, the
///     16 MB limit for resources served from the Mods folder inside archives, the Mods path translation
///     (modTranslate) and the game locations (isGameLocation);
///   - app/Source/EngineHost.c: the 512-byte block limit (0x7FFFFF) for replaced entries;
///   - app/Scripts/prepare_mod_archives.py: OPEN archives are left alone by the AES wrapper;
///   - app/App/ModInstaller.swift: PC-only files, loader files, unsupported .NET / RAGE Plugin Hook files, no .7z;
///   - app/Source/NativeOIV.m: .oiv packages: no ZIP64, only stored or deflated members, no encrypted members;
///   - docs/MODS.md: "Unencrypted archives no longer supported", Mods folder layout, no archive within an archive.
/// No code was copied; the facts were re-implemented. Nothing here was tested on the port itself.
enum IOSPortRules {
    /// Resource versions: the version the port's game reads, and the GTA V Enhanced version it stops on.
    static let resourceVersions: [String: (legacy: Int, enhanced: Int)] = [
        "yft": (162, 171), "ydr": (165, 159), "ydd": (165, 159), "ytd": (13, 5),
    ]
    /// A game resource served from the Mods folder inside an archive must be smaller than this (bytes).
    static let maxResourceInsideArchive = 0xFF_FFFF
    static let openMarker: UInt32 = 0x4E45_504F
    static let rsc7Magic: UInt32 = 0x3743_5352
    /// GTA V's archive header: the integer 0x52504637 (bytes "7FPR"), as the port's loader and CodeWalker check it.
    static let rpf7Magic: UInt32 = 0x5250_4637
    /// Header bytes "RPF7" (0x37465052): written by some tools and by older YTD Studio builds; not the game's order.
    static let rpf7BytesMagic: UInt32 = 0x3746_5052
    /// Files that only raise the PC game's limits or list DLC packs; the port manages those itself.
    static let pcOnlyFiles: Set<String> = ["gameconfig.xml", "dlclist.xml", "extratitleupdatedata.meta", "heapsizes.xml"]
    /// PC loaders the port does not need (it ignores them).
    static let loaderFiles: Set<String> = ["scripthookv.dll", "dinput8.dll", "dsound.dll", "version.dll", "openiv.asi"]
    /// Types the port's installer places inside the game's archives.
    static let archiveTypes: Set<String> = ["yft", "ytd", "ydd", "ydr", "ymt", "ybn", "ycd"]

    /// The version a resource entry declares in an RPF7 table (top 4 bits of each flag word).
    static func resourceVersion(system: UInt32, graphics: UInt32) -> Int {
        Int(((system >> 28) & 0xF) << 4 | ((graphics >> 28) & 0xF))
    }

    /// Why a resource of this name and version stops the port's game, or nil when it is the version it reads.
    static func versionProblem(name: String, version: Int) -> String? {
        let ext = (name as NSString).pathExtension.lowercased()
        guard let v = resourceVersions[ext], version != v.legacy else { return nil }
        let base = (name as NSString).lastPathComponent
        if version == v.enhanced { return "made for GTA V Enhanced (\(base) is version \(version), the port reads \(v.legacy))" }
        return "made for another game version (\(base) is version \(version), the port reads \(v.legacy))"
    }

    /// A first folder the port treats as a game location (anything else is the mod's own folder).
    static func isGameLocation(_ folder: String) -> Bool {
        let f = folder.lowercased()
        if ["x64", "common", "common.rpf", "update", "mods"].contains(f) { return true }
        return f.range(of: "^x64[a-z]?\\.rpf$", options: .regularExpression) != nil
    }

    /// PC (OpenIV) paths to the port's game paths, in the port's order.
    static func translate(_ path: String) -> String {
        var p = path.replacingOccurrences(of: "\\", with: "/")
        let rules: [(String, String)] = [("^mods/", ""), ("^x64[a-z]?\\.rpf/", "x64/"), ("^common\\.rpf/", "common/"),
                                         ("^update/update\\.rpf/", ""), ("^update/x64/dlcpacks/", "x64/dlcPacks/"), ("^x64/dlcpacks/", "x64/dlcPacks/")]
        for (pattern, template) in rules {
            if let re = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
                p = re.stringByReplacingMatches(in: p, range: NSRange(p.startIndex..., in: p), withTemplate: template)
            }
        }
        return p
    }

    /// The game path of a file in a mod folder (the mod's own first folder dropped), or nil when it has none.
    static func gamePath(_ rel: String) -> String? {
        var parts = rel.replacingOccurrences(of: "\\", with: "/").split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return nil }
        if parts.count > 1, !isGameLocation(parts[0]) { parts.removeFirst() }
        guard parts.count > 1, isGameLocation(parts[0]) else { return nil }
        return translate(parts.joined(separator: "/"))
    }
}

struct IOSPortFinding: Identifiable, Equatable {
    enum Level: String, CaseIterable {
        case stops = "Stops the game"
        case ignored = "Left out by the port"
        case unsupported = "Can't run on iPhone"
        case notNeeded = "Not needed on the port"
        case note = "Note"
    }
    enum Fix: String { case none, shrinkResource, markOpen, gameMagic }
    let level: Level
    let path: String
    let message: String
    var fix: Fix = .none
    var id: String { level.rawValue + "|" + path + "|" + message }
}

struct IOSPortReport {
    var name = ""
    var findings: [IOSPortFinding] = []
    var filesChecked = 0, resourcesChecked = 0, archivesChecked = 0
    /// Staged paths of loose resources at or above the port's 16 MB limit, with their sizes.
    var oversized: [String: Int64] = [:]
    var unencryptedArchives: [String] = []
    /// Archives (nested included) whose header bytes read "RPF7" instead of the game's "7FPR".
    var wrongMagicArchives: [String] = []

    var problems: [IOSPortFinding] { findings.filter { $0.level == .stops || $0.level == .ignored } }
    /// Nothing the port would stop on or leave out (unsupported scripts and notes can still be listed).
    var ready: Bool { problems.isEmpty }
    var fixable: Bool { problems.contains { $0.fix != .none } }
    func count(_ l: IOSPortFinding.Level) -> Int { findings.filter { $0.level == l }.count }

    var summary: String {
        if ready { return "\(filesChecked) file(s), \(resourcesChecked) resource(s), \(archivesChecked) archive(s) checked: nothing the iOS port stops on or leaves out." }
        return "\(count(.stops)) problem(s) that stop the game, \(count(.ignored)) file(s) the port leaves out; \(problems.filter { $0.fix != .none }.count) can be fixed here."
    }

    var markdown: String {
        var s = "# iOS port check: \(name)\n\n\(summary)\n\n"
        for l in IOSPortFinding.Level.allCases {
            let f = findings.filter { $0.level == l }
            guard !f.isEmpty else { continue }
            s += "## \(l.rawValue)\n\n" + f.map { "- `\($0.path)`: \($0.message)" }.joined(separator: "\n") + "\n\n"
        }
        s += "Rules come from the GTA V iOS port's published source (MIT). This check was not run on the port itself.\n"
        return s
    }
}

enum IOSPortCompatibility {
    // MARK: Checking

    /// Checks a mod (file, folder, .zip or .oiv) against the port's rules. The input is never changed.
    static func check(_ input: URL, cancel: CancelFlag = CancelFlag()) throws -> IOSPortReport {
        let scoped = input.startAccessingSecurityScopedResource()
        defer { if scoped { input.stopAccessingSecurityScopedResource() } }
        let ext = input.pathExtension.lowercased()
        var report = IOSPortReport(name: input.lastPathComponent)
        if ext == "7z" {
            report.findings.append(.init(level: .note, path: input.lastPathComponent,
                                         message: "The port's installer can't open .7z yet; export as .zip (or .oiv) for it."))
        }
        if ext == "zip" || ext == "oiv" { report.findings += zipFindings(input, isOIV: ext == "oiv") }
        if ext == "oiv" { report.findings += oivFindings(input, label: input.lastPathComponent) }
        let work = try StudioFiles.makeWorkDirectory("YTDStudio-Port")
        defer { try? FileManager.default.removeItem(at: work); ActiveWorkRegistry.shared.remove(work) }
        var notes: [String] = []
        let staged = try UniversalModEngine.stage(input, work: work, options: UniversalModEngine.Options(), cancel: cancel, progress: { _ in }, notes: &notes)
        let isOIV = ext == "oiv" || staged.contains { $0.path.lowercased() == "assembly.xml" }
        for f in staged {
            if cancel.isSet { throw ZipError.cancelled }
            check(f, isOIV: isOIV, into: &report)
        }
        return report
    }

    static func check(_ f: UniversalModEngine.StagedFile, isOIV: Bool, into report: inout IOSPortReport) {
        report.filesChecked += 1
        let lower = f.path.lowercased(), name = (lower as NSString).lastPathComponent, ext = (name as NSString).pathExtension
        if let why = unsupportedReason(lower) { report.findings.append(.init(level: .unsupported, path: f.path, message: why)); return }
        if IOSPortRules.pcOnlyFiles.contains(name) {
            report.findings.append(.init(level: .notNeeded, path: f.path,
                message: "PC limit / DLC-list file: the port manages this itself and an old copy would break the game. Its installer leaves it out; don't copy it into Mods by hand."))
            return
        }
        if IOSPortRules.loaderFiles.contains(name) {
            report.findings.append(.init(level: .notNeeded, path: f.path, message: "PC loader: the port doesn't need it and ignores it."))
            return
        }
        if ext == "asi", ["packfile", "heap", "limit"].contains(where: name.contains) {
            report.findings.append(.init(level: .notNeeded, path: f.path, message: "PC limit adjuster: the port handles those limits itself; it loads but does nothing."))
        }
        if !isOIV, let game = IOSPortRules.gamePath(f.path) {
            let lg = game.lowercased()
            if lg.components(separatedBy: ".rpf/").count > 2 {
                report.findings.append(.init(level: .ignored, path: f.path, message: "Inside an archive within an archive (\(game)); the port doesn't support that yet."))
            }
        }
        if ext == "oiv" { report.findings += oivFindings(f.url, label: f.path) }
        guard let head = readHead(f.url) else { return }
        if head.magic == IOSPortRules.rsc7Magic {
            report.resourcesChecked += 1
            if let why = IOSPortRules.versionProblem(name: name, version: Int(head.word1)) {
                report.findings.append(.init(level: .stops, path: f.path, message: why + ". Use the mod's Legacy (original PC) version."))
            }
            let size = StudioFiles.size(f.url)
            // With a game path, only resources inside an archive are limited (the port unpacked the top-level
            // x64*.rpf / common.rpf); without one (loose files, .oiv content) the installer puts them inside.
            let insideArchive = (!isOIV ? IOSPortRules.gamePath(f.path) : nil).map { $0.lowercased().contains(".rpf/") } ?? true
            if insideArchive, size >= Int64(IOSPortRules.maxResourceInsideArchive) {
                report.oversized[f.path] = size
                report.findings.append(.init(level: .ignored, path: f.path,
                    message: "\(GraphicsBudget.mb(Int(size))) game resource: the port leaves out resources of 16 MB or more placed inside its archives. Reduce its textures to bring it under 16 MB.",
                    fix: .shrinkResource))
            }
        } else if head.magic == IOSPortRules.rpf7Magic || head.magic == IOSPortRules.rpf7BytesMagic {
            report.archivesChecked += 1
            scanArchive(f.url, label: f.path, into: &report)
        }
    }

    private static func unsupportedReason(_ lower: String) -> String? {
        let name = (lower as NSString).lastPathComponent, ext = (name as NSString).pathExtension
        if name.hasPrefix("scripthookvdotnet") || ["cs", "vb"].contains(ext) { return "C# script (ScriptHookVDotNet): the port can't run .NET." }
        if name.hasPrefix("rageplugin") || name == "lspdfr.dll" || (ext == "dll" && lower.split(separator: "/").contains("plugins")) {
            return "RAGE Plugin Hook plugin (like LSPDFR): needs a PC launcher and .NET."
        }
        if ext == "dll", !IOSPortRules.loaderFiles.contains(name) { return "C# script (ScriptHookVDotNet) DLL: the port can't run .NET." }
        return nil
    }

    /// OIV operations the port's installer would leave out (archive within archive, edits inside archives, <delete>).
    static func oivFindings(_ url: URL, label: String, index: PortGameIndex? = nil) -> [IOSPortFinding] {
        guard let (pkg, _) = try? OIVPackage.open(url) else { return [] }
        return PortOIVResolver.plan(pkg, index: index).compactMap { i in
            switch i.status {
            case .ignored: return IOSPortFinding(level: .ignored, path: label + " ▸ " + i.gamePath, message: i.message)
            case .mustReplace: return IOSPortFinding(level: .note, path: label + " ▸ " + i.gamePath, message: i.message)
            case .loads: return nil
            }
        }
    }

    /// The .oiv / .zip container rules of the port's installer.
    static func zipFindings(_ url: URL, isOIV: Bool) -> [IOSPortFinding] {
        var out: [IOSPortFinding] = []
        let label = url.lastPathComponent
        if let eocd = endOfCentralDirectory(url), eocd.offset == 0xFFFF_FFFF || eocd.count == 0xFFFF {
            out.append(.init(level: isOIV ? .stops : .note, path: label,
                             message: "ZIP64 package: the port's .oiv reader skips ZIP64 packages" + (isOIV ? "." : "; unpack it before installing.")))
        }
        if let zip = try? ZipArchiveReader(url: url) {
            for e in zip.entries where !e.isDirectory {
                if e.isEncrypted { out.append(.init(level: .ignored, path: e.path, message: "Password-protected member: the port skips it.")) }
                else if e.method != 0 && e.method != 8 { out.append(.init(level: .ignored, path: e.path, message: "Zip method \(e.method): the port only unpacks stored or deflated members.")) }
            }
        }
        return out
    }

    // MARK: RPF7 tables (read in place, nested archives included)

    struct ArchiveEntry { let name: String; let resource: Bool; let offset: UInt64; let packed: UInt32; let encrypted: Bool; let system: UInt32; let graphics: UInt32 }

    /// The marker and the non-directory entries of the RPF7 table at `base`; nil when it isn't one or is encrypted.
    static func readTable(_ h: FileHandle, base: UInt64, fileSize: UInt64) -> (magic: UInt32, marker: UInt32, entries: [ArchiveEntry])? {
        guard base + 16 <= fileSize, (try? h.seek(toOffset: base)) != nil, let hd = try? h.read(upToCount: 16), hd.count == 16,
              [IOSPortRules.rpf7Magic, IOSPortRules.rpf7BytesMagic].contains(le32(hd, 0)) else { return nil }
        let magic = le32(hd, 0), count = Int(le32(hd, 4)), info = le32(hd, 8), marker = le32(hd, 12)
        guard marker == 0 || marker == IOSPortRules.openMarker else { return (magic, marker, []) }
        let namesLength = Int(info & 0x0FFF_FFFF), shift = Int((info >> 28) & 7)
        guard count > 0, count <= 500_000, namesLength <= 64 << 20, base + 16 + UInt64(count * 16 + namesLength) <= fileSize,
              let toc = try? h.read(upToCount: count * 16), toc.count == count * 16,
              let names = try? h.read(upToCount: namesLength), names.count == namesLength else { return (magic, marker, []) }
        func name(_ o: Int) -> String {
            guard o >= 0, o < names.count, let end = names[names.startIndex + o ..< names.endIndex].firstIndex(of: 0) else { return "" }
            return String(decoding: names[(names.startIndex + o)..<end], as: UTF8.self)
        }
        var out: [ArchiveEntry] = []
        for i in 1..<count {
            let p = i * 16
            if le32(toc, p + 4) == 0x7FFF_FF00 { continue }                     // directory
            let n = name(Int(le16(toc, p)) << shift)
            let size = le24(toc, p + 2), ob = le24(toc, p + 5)
            let resource = ob & 0x80_0000 != 0
            out.append(ArchiveEntry(name: n, resource: resource, offset: UInt64(ob & 0x7F_FFFF) * 512, packed: size,
                                    encrypted: !resource && le32(toc, p + 12) == 1,
                                    system: resource ? le32(toc, p + 8) : 0, graphics: resource ? le32(toc, p + 12) : 0))
        }
        return (magic, marker, out)
    }

    static func scanArchive(_ url: URL, label: String, into report: inout IOSPortReport) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? h.close() }
        let size = UInt64(max(0, StudioFiles.size(url)))
        func walk(_ base: UInt64, _ path: String, _ depth: Int) {
            guard let t = readTable(h, base: base, fileSize: size) else { return }
            if t.magic == IOSPortRules.rpf7BytesMagic {
                report.wrongMagicArchives.append(path)
                report.findings.append(.init(level: .stops, path: path,
                    message: "Header bytes read \"RPF7\"; GTA V's archives read \"7FPR\" (0x52504637). The port's loader and CodeWalker check that value, so this archive isn't recognised. Writing the game's 4 header bytes fixes it.",
                    fix: .gameMagic))
            }
            if t.marker == 0 {
                report.unencryptedArchives.append(path)
                report.findings.append(.init(level: .stops, path: path,
                    message: "Archive saved without encryption (NONE): the port stops with \"Unencrypted archives no longer supported\". Marking it OPEN (as OpenIV saves add-on packs) fixes this without changing its contents.",
                    fix: .markOpen))
            } else if t.marker != IOSPortRules.openMarker {
                report.findings.append(.init(level: .note, path: path, message: "Encrypted archive: the port reads it like the game's own; its contents can't be checked here."))
                return
            }
            for e in t.entries {
                if e.resource {
                    report.resourcesChecked += 1
                    if let why = IOSPortRules.versionProblem(name: e.name, version: IOSPortRules.resourceVersion(system: e.system, graphics: e.graphics)) {
                        report.findings.append(.init(level: .stops, path: path + "/" + e.name, message: why + ". Use the mod's Legacy (original PC) version."))
                    }
                } else if depth < 4, e.name.lowercased().hasSuffix(".rpf"), e.packed == 0, !e.encrypted {
                    report.archivesChecked += 1
                    walk(base + e.offset, path + "/" + e.name, depth + 1)
                }
            }
        }
        walk(0, label, 0)
    }

    /// Changes, in place, the NONE marker of every unencrypted table to OPEN and "RPF7" header bytes to the game's
    /// "7FPR" (nested stored archives too). Only those 4-byte fields change; the tables are plain text either way.
    /// Returns the archives changed, with what was changed.
    @discardableResult
    static func markOpen(_ url: URL, label: String) throws -> [String] {
        let h = try FileHandle(forUpdating: url)
        defer { try? h.close() }
        let size = UInt64(max(0, StudioFiles.size(url)))
        var changed: [String] = []
        func walk(_ base: UInt64, _ path: String, _ depth: Int) throws {
            guard let t = readTable(h, base: base, fileSize: size) else { return }
            var what: [String] = []
            if t.magic == IOSPortRules.rpf7BytesMagic {
                try h.seek(toOffset: base)
                try h.write(contentsOf: Data("7FPR".utf8))                  // 0x52504637 little-endian
                what.append("7FPR header")
            }
            if t.marker == 0 {
                try h.seek(toOffset: base + 12)
                try h.write(contentsOf: Data([0x4F, 0x50, 0x45, 0x4E]))   // "OPEN", little-endian 0x4E45504F
                what.append("OPEN")
            } else if t.marker != IOSPortRules.openMarker {
                if !what.isEmpty { changed.append(path + " (" + what.joined(separator: ", ") + ")") }
                return
            }
            if !what.isEmpty { changed.append(path + " (" + what.joined(separator: ", ") + ")") }
            for e in t.entries where !e.resource && depth < 4 && e.name.lowercased().hasSuffix(".rpf") && e.packed == 0 && !e.encrypted {
                try walk(base + e.offset, path + "/" + e.name, depth + 1)
            }
        }
        try walk(0, label, 0)
        try h.synchronize()
        return changed
    }

    // MARK: Making a mod port-ready

    struct ReadyResult {
        var before: IOSPortReport
        var after: IOSPortReport
        var optimize: UniversalModEngine.OptimizeResult?
        var outputURL: URL?
        var passes = 0
        /// Archives whose header was fixed (NONE → OPEN, "RPF7" bytes → "7FPR").
        var markedOpen: [String] = []
        var log: [String] = []
        /// True only when the final export was re-checked and nothing the port stops on or leaves out remains.
        var ready: Bool { outputURL != nil && after.ready }
    }

    static let shrinkSteps = [2048, 1024, 512, 256]

    /// Optimises the mod with `options` and fixes what the port would stop on or leave out:
    /// resources of 16 MB or more get smaller texture limits (pass by pass, re-measured each time),
    /// NONE archives are marked OPEN. The export is checked again before it is reported ready.
    /// The input is never changed; the export goes into `outputDirectory`.
    static func makeReady(_ input: URL, outputDirectory: URL, options: UniversalModEngine.Options,
                          cancel: CancelFlag = CancelFlag(), progress: @escaping UniversalModEngine.Progress = { _ in }) throws -> ReadyResult {
        progress("Checking against the iOS port's rules")
        let before = try check(input, cancel: cancel)
        var result = ReadyResult(before: before, after: before)
        var opts = options
        var pending = before.oversized
        let fm = FileManager.default
        var lastOutput: URL? = nil
        for pass in 0..<(shrinkSteps.count + 1) {
            if cancel.isSet { throw ZipError.cancelled }
            for path in pending.keys where pass > 0 {
                let current = opts.fileMaxEdge[path].flatMap { $0 > 0 ? $0 : nil } ?? opts.policy.maxEdge
                guard let next = shrinkSteps.first(where: { $0 < current }) else { continue }
                opts.fileMaxEdge[path] = next
                result.log.append("Pass \(pass + 1): \(path) limited to \(next) px.")
            }
            let passDir = outputDirectory.appendingPathComponent(".port-pass-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: passDir, withIntermediateDirectories: true)
            progress(pass == 0 ? "Optimising" : "Optimising again (pass \(pass + 1))")
            let r = try UniversalModEngine.optimize(input, outputDirectory: passDir, options: opts, cancel: cancel, progress: progress)
            result.passes = pass + 1
            guard let out = r.outputURL else {
                // Nothing changed with these limits: try the next, smaller limit for oversized files.
                try? fm.removeItem(at: passDir)
                if result.optimize == nil { result.optimize = r }
                if pass == 0 && !pending.isEmpty { continue }
                break
            }
            if let lastOutput { try? fm.removeItem(at: lastOutput.deletingLastPathComponent()) }
            lastOutput = out; result.optimize = r
            let after = try check(out, cancel: cancel)
            let still = after.oversized
            let canShrink = still.keys.contains { p in
                let e = opts.fileMaxEdge[p].flatMap { $0 > 0 ? $0 : nil } ?? opts.policy.maxEdge
                return shrinkSteps.contains { $0 < e }
            }
            if still.isEmpty || !canShrink { break }
            var isDir: ObjCBool = false
            let container = ["zip", "oiv"].contains(input.pathExtension.lowercased())
                || (fm.fileExists(atPath: input.path, isDirectory: &isDir) && isDir.boolValue)
            // A single file is exported under its own name; its limits stay keyed by the input's path.
            pending = container ? still : before.oversized
        }
        let headerFixes = before.problems.contains { $0.fix == .markOpen || $0.fix == .gameMagic }
        let final: URL
        if let produced = lastOutput {
            // Move the export out of the pass folder (never over an existing file).
            final = StudioFiles.uniqueURL(in: outputDirectory, name: produced.lastPathComponent)
            try fm.moveItem(at: produced, to: final)
            try? fm.removeItem(at: produced.deletingLastPathComponent())
        } else if headerFixes {
            // No texture change was needed: the header fixes go on a copy of the input.
            result.log.append("No texture changes were needed; the header fixes were applied to a copy.")
            let scoped = input.startAccessingSecurityScopedResource()
            defer { if scoped { input.stopAccessingSecurityScopedResource() } }
            final = StudioFiles.uniqueURL(in: outputDirectory, name: input.lastPathComponent)
            try fm.copyItem(at: input, to: final)
        } else { result.after = before; return result }
        result.outputURL = final
        // OPEN markers: on the export only.
        let ext = final.pathExtension.lowercased()
        if ext == "rpf" {
            result.markedOpen = try markOpen(final, label: final.lastPathComponent)
        } else if ext == "zip" || ext == "oiv" {
            result.markedOpen = try markOpenInZip(final, cancel: cancel)
        } else {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: final.path, isDirectory: &isDir), isDir.boolValue,
               let e = fm.enumerator(at: final, includingPropertiesForKeys: nil) {
                while let u = e.nextObject() as? URL {
                    if u.pathExtension.lowercased() == "rpf" { result.markedOpen += try markOpen(u, label: u.lastPathComponent) }
                }
            }
        }
        if !result.markedOpen.isEmpty { result.log.append("Archive headers fixed: " + result.markedOpen.joined(separator: ", ")) }
        progress("Checking the export")
        result.after = try check(final, cancel: cancel)
        return result
    }

    /// Rewrites a .zip/.oiv whose RPF members have NONE tables, with those tables marked OPEN. Other members
    /// are copied unchanged. The rewritten package replaces the export only after it re-reads cleanly.
    static func markOpenInZip(_ url: URL, cancel: CancelFlag) throws -> [String] {
        let fm = FileManager.default
        let zip = try ZipArchiveReader(url: url)
        let work = try StudioFiles.makeWorkDirectory("YTDStudio-PortZip")
        defer { try? fm.removeItem(at: work); ActiveWorkRegistry.shared.remove(work) }
        var changed: [String] = [], needed = false
        var local: [String: URL] = [:]
        for e in zip.entries where !e.isDirectory && e.path.lowercased().hasSuffix(".rpf") {
            guard StudioFiles.isSafeRelativePath(e.path) else { continue }
            let dst = work.appendingPathComponent("m-\(local.count).rpf")
            try zip.extract(e, to: dst, cancel: cancel)
            let c = try markOpen(dst, label: e.path)
            if !c.isEmpty { needed = true; changed += c; local[e.path] = dst } else { try? fm.removeItem(at: dst) }
        }
        guard needed else { return [] }
        let rebuilt = work.appendingPathComponent("rebuilt." + url.pathExtension)
        let w = try ZipArchiveWriter(creating: rebuilt)
        for e in zip.entries {
            if cancel.isSet { throw ZipError.cancelled }
            if e.isDirectory { try w.addDirectory(e.path); continue }
            if let file = local[e.path] { try w.add(path: e.path, file: file, compress: false); continue }
            let tmp = work.appendingPathComponent("copy.bin")
            try? fm.removeItem(at: tmp)
            try zip.extract(e, to: tmp, cancel: cancel)
            try w.add(path: e.path, file: tmp, compress: e.method == 8)
            try? fm.removeItem(at: tmp)
        }
        _ = try w.finish()   // re-reads every member before it returns
        // Swap in the rebuilt package; the previous export is kept until the move succeeded.
        let previous = work.appendingPathComponent("previous." + url.pathExtension)
        try fm.moveItem(at: url, to: previous)
        do { try fm.moveItem(at: rebuilt, to: url) } catch { try? fm.moveItem(at: previous, to: url); throw error }
        return changed
    }

    // MARK: Small readers

    private static func readHead(_ url: URL) -> (magic: UInt32, word1: UInt32)? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: 8), d.count == 8 else { return nil }
        return (le32(d, 0), le32(d, 4))
    }

    /// Central-directory offset and entry count from a zip's end record.
    static func endOfCentralDirectory(_ url: URL) -> (offset: UInt32, count: UInt16)? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        let size = UInt64(max(0, StudioFiles.size(url)))
        guard size >= 22 else { return nil }
        let tail = min(size, 65_557)
        guard (try? h.seek(toOffset: size - tail)) != nil, let d = try? h.read(upToCount: Int(tail)), d.count >= 22 else { return nil }
        var i = d.count - 22
        while i >= 0 {
            if le32(d, i) == 0x0605_4B50 { return (le32(d, i + 16), UInt16(le16(d, i + 10))) }
            i -= 1
        }
        return nil
    }

    private static func le16(_ d: Data, _ o: Int) -> UInt32 { let b = d.startIndex + o; return UInt32(d[b]) | UInt32(d[b + 1]) << 8 }
    private static func le24(_ d: Data, _ o: Int) -> UInt32 { let b = d.startIndex + o; return UInt32(d[b]) | UInt32(d[b + 1]) << 8 | UInt32(d[b + 2]) << 16 }
    private static func le32(_ d: Data, _ o: Int) -> UInt32 { let b = d.startIndex + o; return UInt32(d[b]) | UInt32(d[b + 1]) << 8 | UInt32(d[b + 2]) << 16 | UInt32(d[b + 3]) << 24 }
}
