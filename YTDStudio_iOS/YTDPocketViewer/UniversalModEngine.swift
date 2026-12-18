import Foundation

// Universal mod workflow: import (file, folder, ZIP, OIV, RPF incl. nested) -> identify every file ->
// route each one to its specialised handler -> report dependencies, duplicates, graphics-memory use and
// safe optimisation opportunities -> optionally apply texture reduction -> rebuild containers ->
// validate -> export. Only texture data is ever modified automatically; audio, collision, navigation,
// animation, scripts and binaries are analysed and preserved byte-for-byte.

enum ModFileCategory: String, CaseIterable, Codable {
    case textureDictionary = "Texture dictionary"
    case modelWithTextures = "Model / particle resource"
    case collisionOrNavigation = "Collision / navigation / animation"
    case metadata = "Metadata (map, archetype, ymt)"
    case otherResource = "Other GTA resource"
    case archive = "RPF archive"
    case package = "Package (OIV/ZIP)"
    case audio = "Audio"
    case plugin = "ASI / DLL plugin"
    case script = "Script / configuration"
    case image = "Image"
    case other = "Other"

    static func classify(_ path: String) -> ModFileCategory {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "ytd": return .textureDictionary
        case "ydr", "ydd", "yft", "ypt": return .modelWithTextures
        case "ybn", "ynv", "ynd", "ycd", "yld", "yed": return .collisionOrNavigation
        case "ymap", "ytyp", "ymt", "ymf": return .metadata
        case "yvr", "ywr", "ypdb", "yfd": return .otherResource
        case "rpf": return .archive
        case "oiv", "zip": return .package
        case "awc", "rel", "wav", "ogg", "mp3": return .audio
        case "asi", "dll": return .plugin
        case "cs", "lua", "js", "ini", "cfg", "json", "xml", "meta", "txt", "vb": return .script
        case "png", "jpg", "jpeg", "dds", "tga", "bmp": return .image
        default: return .other
        }
    }
}

struct ModFileReport: Identifiable {
    var id: String { path }
    let path: String
    let category: ModFileCategory
    let bytes: Int64
    var sha256: String = ""
    var summary: String = ""
    var details: [String] = []
    var warnings: [String] = []
    var dependencies: [String] = []
    var textureCount = 0
    var gpuBytes = 0
    /// Estimated GPU bytes after applying the current policy (equal to gpuBytes when nothing changes).
    var gpuBytesAfter = 0
    /// Graphics memory declared by the RSC7 page flags (what the game allocates), now / after the policy.
    var declaredBytes = 0
    var declaredBytesAfter = 0
    var reducibleTextures = 0
    /// Graphics-memory budget checks (texture dictionaries only; nil when no budget is set).
    var overBudget: Bool? = nil
    var fitsAfter: Bool? = nil
    var alternativePath: String? = nil
    /// One row per texture: what the current settings will do to it (from the same plan the optimiser runs).
    var texturePlan: [TexturePlanRow] = []
}

struct TexturePlanRow: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let format: String
    let width: Int, height: Int, mips: Int
    let newWidth: Int, newHeight: Int
    let bytes: Int, newBytes: Int
    /// Empty when the texture is reduced.
    let keptBecause: String
}

struct ModAnalysisReport {
    var source: String = ""
    var files: [ModFileReport] = []
    var notes: [String] = []
    var duplicates: [[String]] = []
    var unresolvedDependencies: [String] = []
    var totalBytes: Int64 { files.reduce(0) { $0 + $1.bytes } }
    var gpuBytes: Int { files.reduce(0) { $0 + $1.gpuBytes } }
    var gpuBytesAfter: Int { files.reduce(0) { $0 + $1.gpuBytesAfter } }
    var declaredBytes: Int { files.reduce(0) { $0 + $1.declaredBytes } }
    var declaredBytesAfter: Int { files.reduce(0) { $0 + $1.declaredBytesAfter } }
    var reducibleTextures: Int { files.reduce(0) { $0 + $1.reducibleTextures } }
    var overBudgetFiles: [ModFileReport] { files.filter { $0.overBudget == true } }
    var stillOverBudgetFiles: [ModFileReport] { files.filter { $0.overBudget == true && $0.fitsAfter == false } }
    var alternativesFound: Int { files.filter { $0.alternativePath != nil }.count }
    var counts: [(ModFileCategory, Int)] {
        ModFileCategory.allCases.compactMap { c in let n = files.filter { $0.category == c }.count; return n > 0 ? (c, n) : nil }
    }

    /// Plain-text report suitable for sharing.
    var markdown: String {
        func mb(_ b: Int) -> String { String(format: "%.2f MB", Double(b) / 1_048_576) }
        var s = "# YTD Studio mod analysis\n\nSource: \(source)\n\n"
        s += "Files: \(files.count), total \(mb(Int(totalBytes)))\n\n"
        s += "Estimated texture GPU memory: \(mb(gpuBytes)) -> \(mb(gpuBytesAfter)) with the selected policy "
        s += "(\(reducibleTextures) texture(s) reducible). Estimates are computed from width, height, format and mip count; "
        s += "they are not runtime measurements.\n"
        s += "Declared graphics memory (RSC7 page flags, what the game allocates): \(mb(declaredBytes)) -> \(mb(declaredBytesAfter)).\n\n"
        for (c, n) in counts { s += "- \(c.rawValue): \(n)\n" }
        if !duplicates.isEmpty { s += "\n## Duplicate files (identical SHA-256)\n" + duplicates.map { "- " + $0.joined(separator: ", ") }.joined(separator: "\n") + "\n" }
        if !unresolvedDependencies.isEmpty {
            s += "\n## References not found in this mod\nThese usually point at base-game assets; they are listed so missing files can be spotted.\n"
            s += unresolvedDependencies.prefix(200).map { "- \($0)" }.joined(separator: "\n") + "\n"
        }
        if !notes.isEmpty { s += "\n## Notes\n" + notes.map { "- \($0)" }.joined(separator: "\n") + "\n" }
        s += "\n## Files\n"
        for f in files {
            s += "\n### \(f.path)\n\(f.category.rawValue), \(f.bytes) bytes\(f.sha256.isEmpty ? "" : ", sha256 \(f.sha256.prefix(16))…")\n"
            if !f.summary.isEmpty { s += f.summary + "\n" }
            for d in f.details { s += "- \(d)\n" }
            for w in f.warnings { s += "- ⚠️ \(w)\n" }
            if !f.dependencies.isEmpty { s += "- Depends on: \(f.dependencies.joined(separator: ", "))\n" }
        }
        return s
    }
}

/// The ten stages a mod goes through, in order. Reported as each starts (never estimated).
enum ProcessingStage: Int, CaseIterable, Comparable {
    case importing = 1, inspecting, readingArchives, analyzing, calculatingMemory, optimizing, rebuilding, validating, exporting, cleaning
    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }
    var title: String {
        ["Importing", "Inspecting", "Reading archives", "Analyzing assets", "Calculating memory", "Optimizing", "Rebuilding",
         "Validating", "Exporting", "Cleaning temporary files"][rawValue - 1]
    }
    var label: String { "Stage \(rawValue) of 10: \(title)" }
}

enum UniversalModEngine {
    typealias Progress = (String) -> Void
    /// Depth used by single-file inspection: archives and packages list their members but are not expanded.
    static let inspectorDepth = 99
    /// How many ZIP/OIV packages deep analysis and optimisation will go (e.g. ZIP ▸ OIV ▸ content).
    static let maxPackageDepth = 4

    struct Options {
        var policy: TextureReductionPolicy = {
            var p = TextureReductionPolicy(maxEdge: 2048); p.resample = true; p.convertOpaqueDXT5 = true; return p
        }()
        /// Lossless RSC7 re-deflate of every GTA resource (output must inflate to identical bytes).
        var recompressResources = false
        /// Graphics-memory budget per texture dictionary, per-category limits, lower-resolution alternatives.
        var budget = GraphicsBudget()
        /// Filled by analyze/optimize when alternatives are enabled: every YTD in the import, by file name.
        var alternatives: TextureAlternativeIndex? = nil
        /// "7FPR" headers are GTA V's own byte order (see RPF7ArchiveEditor.MagicVariant): opened by default.
        var allowSwappedMagic = true
        var includeEmbeddedTextures = true
        /// Hard cap for ZIP/OIV expansion (zip-bomb guard).
        var maxExpandedBytes: UInt64 = 8 << 30
        var hashFiles = true
        /// Item paths whose optimised version failed export verification: their originals are kept.
        var preservePaths: Set<String> = []
        /// Reopen the exported mod and verify it against the original's functionality profile (ModIntegrity).
        var verifyExport = true
        /// Test-only fault injection: called with (item path, written file) after a texture dictionary is
        /// rewritten, so the regression suite can prove that a broken output is detected and repaired.
        var faultInjection: ((String, URL) -> Void)? = nil
        /// Per-file longest-edge overrides by item path (0 = keep the file's textures unchanged).
        var fileMaxEdge: [String: Int] = [:]
        /// Per-texture overrides by item path, then lowercased texture name (0 = keep unchanged).
        var textureOverrides: [String: [String: Int]] = [:]
        /// Audio (AWC/WAV, loose or inside packages and RPF archives). Default: Original Quality, untouched.
        var audio = AudioSettings()
        /// Called with each processing stage as it starts.
        var onStage: ((ProcessingStage) -> Void)? = nil
        /// Called as soon as each file inside the mod has been processed and measured (live progress).
        var onItem: ((ItemResult) -> Void)? = nil
    }

    // MARK: Staging

    /// A file to analyse: its display path and a local URL (extracted into `work` when needed).
    struct StagedFile { let path: String; let url: URL }

    static func stage(_ input: URL, work: URL, options: Options, cancel: CancelFlag, progress: Progress, notes: inout [String]) throws -> [StagedFile] {
        var isDir: ObjCBool = false
        _ = FileManager.default.fileExists(atPath: input.path, isDirectory: &isDir)
        if isDir.boolValue {
            let base = input.standardizedFileURL.path
            let e = FileManager.default.enumerator(at: input, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles])
            var out: [StagedFile] = []
            while let u = e?.nextObject() as? URL {
                if cancel.isSet { throw ZipError.cancelled }
                guard (try? u.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                let rel = String(u.standardizedFileURL.path.dropFirst(base.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                out.append(StagedFile(path: rel, url: u))
            }
            return out.sorted { $0.path < $1.path }
        }
        let ext = input.pathExtension.lowercased()
        if ext == "zip" || ext == "oiv" {
            let zip = try ZipArchiveReader(url: input)
            let declared = zip.entries.reduce(UInt64(0)) { $0 + $1.uncompressedSize }
            guard declared <= options.maxExpandedBytes else { throw YTDError("The package expands to \(declared) bytes, above the safety limit.") }
            let dest = work.appendingPathComponent("expanded", isDirectory: true)
            progress("Extracting \(input.lastPathComponent)")
            var skipped = 0
            for e in zip.entries where !e.isDirectory {
                if cancel.isSet { throw ZipError.cancelled }
                guard StudioFiles.isSafeRelativePath(e.path) else { notes.append("Refused unsafe path \(e.path)"); continue }
                do { try zip.extract(e, to: dest.appendingPathComponent(e.path), cancel: cancel) }
                catch { notes.append("\(e.path): \(error.localizedDescription)"); skipped += 1 }
            }
            if skipped > 0 { notes.append("\(skipped) member(s) could not be extracted and were left out of the analysis.") }
            return try stage(dest, work: work, options: options, cancel: cancel, progress: progress, notes: &notes)
        }
        return [StagedFile(path: input.lastPathComponent, url: input)]
    }

    // MARK: Analysis

    static func analyze(_ input: URL, options: Options = Options(), cancel: CancelFlag = CancelFlag(), progress: @escaping Progress = { _ in }) throws -> ModAnalysisReport {
        try StudioMemory.requireHeadroom(for: "starting analysis")
        let scoped = input.startAccessingSecurityScopedResource()
        defer { if scoped { input.stopAccessingSecurityScopedResource() } }
        let work = try StudioFiles.makeWorkDirectory("ModAnalysis")
        defer { StudioFiles.finishWorkDirectory(work) }
        var report = ModAnalysisReport(source: input.lastPathComponent)
        let files = try stage(input, work: work, options: options, cancel: cancel, progress: progress, notes: &report.notes)
        var options = options
        if options.budget.useLowerResolutionAlternatives && options.budget.perFileBytes != nil {
            progress("Indexing texture dictionaries for lower-resolution copies")
            options.alternatives = TextureAlternativeIndex.build(files, work: work, maxExpandedBytes: options.maxExpandedBytes, cancel: cancel)
        }
        MetaNames.register(assetNames: files.map { (($0.path as NSString).lastPathComponent as NSString).deletingPathExtension })

        let allNames = Set(files.map { ($0.path as NSString).lastPathComponent.lowercased() })
        for f in files {
            if cancel.isSet { throw ZipError.cancelled }
            try StudioMemory.requireHeadroom(for: "analysing \(f.path)")
            progress("Analysing \(f.path)")
            report.files += try studioAutoreleasepool { try analyzeFile(f, options: options, availableFiles: allNames, work: work, cancel: cancel, depth: 0, notes: &report.notes) }
        }
        // Duplicates.
        if options.hashFiles {
            let groups = Dictionary(grouping: report.files.filter { !$0.sha256.isEmpty && $0.bytes > 0 }, by: \.sha256)
            report.duplicates = groups.values.filter { $0.count > 1 }.map { $0.map(\.path).sorted() }.sorted { $0[0] < $1[0] }
        }
        // Dependencies that do not resolve to a file in this mod.
        let stems = Set(report.files.map { (($0.path as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased() })
        let unresolved = Set(report.files.flatMap(\.dependencies).filter { dep in
            let d = dep.lowercased()
            if d.hasPrefix("0x") { return true }
            if d.hasSuffix(".dll") || d.hasSuffix(".asi") { return !allNames.contains(d) && PluginScriptAnalyzer.knownLoaders[d] == nil }
            if d.contains(":") { let name = String(d.split(separator: ":").last ?? ""); return !stems.contains(name) }
            return false
        })
        report.unresolvedDependencies = unresolved.sorted()
        return report
    }

    static func analyzeFile(_ f: StagedFile, options: Options, availableFiles: Set<String>, work: URL, cancel: CancelFlag, depth: Int, notes: inout [String]) throws -> [ModFileReport] {
        let size = StudioFiles.size(f.url)
        let cat = ModFileCategory.classify(f.path)
        var r = ModFileReport(path: f.path, category: cat, bytes: size)
        if options.hashFiles { r.sha256 = (try? StudioHash.sha256Hex(of: f.url)) ?? "" }
        let ext = f.url.pathExtension.lowercased()
        switch cat {
        case .textureDictionary, .modelWithTextures:
            texture(&r, url: f.url, options: options, embedded: cat == .modelWithTextures)
            if cat == .modelWithTextures { inspectResource(&r, url: f.url, includeTextures: false) }
        case .collisionOrNavigation, .metadata, .otherResource:
            inspectResource(&r, url: f.url, includeTextures: false)
            if cat == .collisionOrNavigation { r.details.append("Safety-critical data: analysed only, never modified automatically.") }
        case .archive:
            return try rpf(f, report: r, options: options, availableFiles: availableFiles, work: work, cancel: cancel, depth: depth, notes: &notes)
        case .package:
            var isOIV = false
            if ext == "oiv", let (pkg, _) = try? OIVPackage.open(f.url) {
                isOIV = true
                r.summary = "OpenIV package \"\(pkg.name)\" \(pkg.version) by \(pkg.author)"
                r.details.append("\(pkg.operations.count) install operation(s); \(pkg.unsupported.count) not supported for automatic install")
                for (k, ops) in pkg.conflicts { r.warnings.append("Conflict: \(ops.count) operations target \(k.replacingOccurrences(of: "|", with: " ▸ "))") }
                for m in pkg.missingSources() { r.warnings.append("Missing source content/\(m.source ?? "")") }
                r.dependencies += Set(pkg.operations.compactMap { $0.archiveChain.first }).sorted()
                r.details.append("Game archives named above are install targets, not inputs: textures are optimised inside the package's own content/ folder.")
            }
            guard let zip = try? ZipArchiveReader(url: f.url) else {
                if !isOIV { r.warnings.append("Not a readable ZIP/OIV.") }
                return [r]
            }
            if !isOIV { r.summary = "ZIP with \(zip.entries.count) member(s)" }
            // Packages are expanded so the textures and archives they carry are analysed too
            // (single-file inspection uses inspectorDepth and only shows the package itself).
            guard depth < maxPackageDepth else {
                if depth != inspectorDepth { r.warnings.append("Nested deeper than \(maxPackageDepth) packages; contents not opened.") }
                return [r]
            }
            let declared = zip.entries.reduce(UInt64(0)) { $0 + $1.uncompressedSize }
            guard declared <= options.maxExpandedBytes else { r.warnings.append("Expands to \(declared) bytes, above the safety limit; not opened."); return [r] }
            let sub = work.appendingPathComponent("nested-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: sub) }
            var reports = [r]
            for e in zip.entries where !e.isDirectory {
                if cancel.isSet { throw ZipError.cancelled }
                guard StudioFiles.isSafeRelativePath(e.path) else { notes.append("\(f.path): refused unsafe path \(e.path)"); continue }
                let u = sub.appendingPathComponent(e.path)
                do { try zip.extract(e, to: u, cancel: cancel) } catch { notes.append("\(f.path)/\(e.path): \(error.localizedDescription)"); continue }
                reports += try studioAutoreleasepool { try analyzeFile(StagedFile(path: f.path + "/" + e.path, url: u), options: options, availableFiles: availableFiles, work: work, cancel: cancel, depth: depth + 1, notes: &notes) }
                try? FileManager.default.removeItem(at: u)
            }
            return reports
        case .audio:
            if let d = try? Data(contentsOf: f.url, options: .mappedIfSafe) {
                let a = AudioEngine.inspect(name: f.path, data: d)
                r.summary = a.format
                r.details += a.facts.map { "\($0.0): \($0.1)" }
                if let t = a.durationSeconds { r.details.append(String(format: "Duration: %.1f s", t)) }
                if !a.streams.isEmpty { r.details.append("\(a.streams.count) stream(s): " + a.streams.prefix(8).map { String(format: "0x%08X %@", $0.id, $0.codecName) }.joined(separator: ", ")) }
                r.warnings += a.warnings
            }
        case .plugin:
            if let d = try? Data(contentsOf: f.url, options: .mappedIfSafe) {
                let p = PluginScriptAnalyzer.analyzeBinary(name: f.path, data: d, availableFiles: availableFiles)
                r.summary = "\(p.kind), \(p.architecture)"
                r.details += p.findings; r.warnings += p.warnings; r.dependencies += p.dependencies
                r.details.append("Static analysis only: this does not prove the plugin works in a given GTA V build.")
            }
        case .script:
            if size <= 8 << 20, let d = try? Data(contentsOf: f.url) {
                let p = PluginScriptAnalyzer.analyzeText(name: f.path, data: d)
                r.summary = p.kind; r.details += p.findings; r.warnings += p.warnings; r.dependencies += p.dependencies
            }
        case .image where ext == "dds":
            dds(&r, url: f.url, options: options)
        case .image, .other:
            r.summary = cat.rawValue
        }
        return [r]
    }

    /// Budget-aware source and policy for one texture dictionary: a lower-resolution copy from the same
    /// download when the original is over budget (and one with identical texture names exists), then the
    /// category limit and budget-driven downscaling.
    struct BudgetPlan {
        let doc: YTDDocument
        let policy: TextureReductionPolicy
        let alternative: TextureAlternativeIndex.Candidate?
        /// Estimated texture memory before / after.
        let originalBytes: Int
        let afterBytes: Int
        /// Budget figures (larger of estimate and declared page memory) before / after.
        let requiredBefore: Int
        let requiredAfter: Int
        let fits: Bool?
        let category: TextureUseCategory
        let rejected: [String]
        var plan: [(YTDTexture, TextureReduction.Decision)] { doc.planTextureReduction(policy: policy) }
    }

    /// The general policy with the category's size limit applied (used for loose DDS textures).
    static func categoryPolicy(_ path: String, _ options: Options) -> TextureReductionPolicy {
        var p = basePolicy(path, options)
        if let e = options.budget.categoryMaxEdge[TextureUseCategory.classify(path)] { p.maxEdge = min(p.maxEdge, e) }
        return p
    }

    /// The general policy with this file's own overrides (per-file limit, per-texture limits) applied.
    static func basePolicy(_ path: String, _ options: Options) -> TextureReductionPolicy {
        var p = options.policy
        if let e = options.fileMaxEdge[path] {
            if e <= 0 { p.maxEdge = 16384; p.scaleSteps = 0; p.scalePercent = 100; p.resample = false; p.normalMaxEdge = nil; p.specularMaxEdge = nil; p.diffuseMaxEdge = nil; p.decalMaxEdge = nil; p.convertOpaqueDXT5 = false }
            else { p.maxEdge = e }
        }
        if let t = options.textureOverrides[path] { p.nameCaps.merge(t) { _, new in new } }
        return p
    }

    static func budgetPlan(_ doc: YTDDocument, path: String, options: Options, embedded: Bool) -> BudgetPlan {
        var source = doc
        var alt: TextureAlternativeIndex.Candidate? = nil
        var rejected: [String] = []
        let original = GraphicsBudget.estimatedBytes(doc)
        let required = GraphicsBudget.requiredBytes(doc)
        if !embedded, options.budget.useLowerResolutionAlternatives, let limit = options.budget.perFileBytes, required > limit,
           let index = options.alternatives {
            if let c = index.alternative(forPath: path, original: doc, currentBytes: required, budget: limit),
               let data = try? Data(contentsOf: c.url, options: .mappedIfSafe), let d = try? YTDDocument.open(url: c.url, data: data) {
                source = d; alt = c
            }
            rejected = index.rejected(forPath: path, original: doc)
        }
        var budget = options.budget
        if (options.fileMaxEdge[path] ?? -1) == 0 { budget.perFileBytes = nil; budget.categoryMaxEdge = [:] }   // "keep this file" wins
        let decision = GraphicsBudget.decide(for: source, path: path, base: basePolicy(path, options), budget: budget)
        return BudgetPlan(doc: source, policy: decision.policy, alternative: alt, originalBytes: original, afterBytes: decision.after,
                          requiredBefore: required, requiredAfter: decision.requiredAfter,
                          fits: decision.fits, category: decision.category, rejected: rejected)
    }

    private static func texture(_ r: inout ModFileReport, url: URL, options: Options, embedded: Bool) {
        guard options.includeEmbeddedTextures || !embedded else { return }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { r.warnings.append("Unreadable."); return }
        if let h = RSC7Header.read(data), h.virtualSize > StudioMemory.maxInMemoryResourceBytes {
            r.warnings.append("Too large to open safely in memory on this device (\(h.virtualSize) bytes inflated)."); return
        }
        do {
            let doc = try YTDDocument.open(url: url, data: data, allowEmbedded: embedded)
            let bp = budgetPlan(doc, path: r.path, options: options, embedded: embedded)
            let plan = bp.plan
            r.textureCount = doc.textures.count
            r.gpuBytes = bp.originalBytes
            r.gpuBytesAfter = bp.afterBytes
            r.declaredBytes = doc.declaredGraphicsBytes
            r.declaredBytesAfter = bp.alternative == nil ? doc.predictedDeclaredGraphics(after: plan) : bp.doc.predictedDeclaredGraphics(after: plan)
            if let why = doc.repackBlocker(), !plan.allSatisfy({ if case .keep = $0.1 { return true }; return false }) {
                r.warnings.append("Declared graphics memory cannot shrink for this file (\(why)); only the texture data gets smaller.")
            }
            r.reducibleTextures = bp.alternative != nil ? doc.textures.count : plan.filter { if case .reduce = $0.1 { return true }; return false }.count
            if let alt = bp.alternative {
                r.alternativePath = alt.path
                r.details.append("Lower-resolution copy in this download: \(alt.path) (\(alt.maxEdge) px, est. \(GraphicsBudget.mb(alt.estimatedBytes)))")
            }
            r.details += bp.rejected
            for t in doc.textures where max(t.width, t.height) > 4096 { r.warnings.append("\(t.name) is \(t.width)×\(t.height): oversized for most hardware.") }
            for (t, d) in plan {
                let bytes = TextureFormatInfo.chainBytes(format: t.format, width: t.width, height: t.height, mips: t.mipLevels) ?? t.data.count
                switch d {
                case .reduce(let p):
                    r.texturePlan.append(TexturePlanRow(name: t.name, format: t.formatName, width: t.width, height: t.height, mips: t.mipLevels,
                                                        newWidth: p.newWidth, newHeight: p.newHeight, bytes: bytes, newBytes: p.newBytes, keptBecause: ""))
                case .keep(let why):
                    r.texturePlan.append(TexturePlanRow(name: t.name, format: t.formatName, width: t.width, height: t.height, mips: t.mipLevels,
                                                        newWidth: t.width, newHeight: t.height, bytes: bytes, newBytes: bytes, keptBecause: why))
                }
                switch d {
                case .reduce(let p):
                    r.details.append("\(t.name): \(t.width)×\(t.height) \(t.formatName), \(t.mipLevels) mips -> \(p.newWidth)×\(p.newHeight)" + (p.convert ? " DXT1" : ""))
                case .keep(let why):
                    r.details.append("\(t.name): \(t.width)×\(t.height) \(t.formatName), \(t.mipLevels) mips — kept (\(why))")
                }
            }
            if let limit = options.budget.perFileBytes, !embedded || bp.requiredBefore > limit {
                r.overBudget = bp.requiredBefore > limit
                r.fitsAfter = bp.fits
                if bp.requiredBefore > limit {
                    r.warnings.append("\(r.path) needs \(GraphicsBudget.mb(bp.requiredBefore)) of graphics memory, above the \(GraphicsBudget.mb(limit)) budget"
                        + (bp.fits == true ? "; after optimisation \(GraphicsBudget.mb(bp.requiredAfter)) — fits." : "; after optimisation still \(GraphicsBudget.mb(bp.requiredAfter)) — lower the minimum edge or the size limits."))
                }
            }
            r.summary = "\(doc.textures.count) texture(s)" + (embedded ? " in \(doc.dictionaryOffsets.count) embedded dictionar\(doc.dictionaryOffsets.count == 1 ? "y" : "ies")" : "")
                + ", est. texture memory \(GraphicsBudget.mb(r.gpuBytes)) → \(GraphicsBudget.mb(r.gpuBytesAfter))"
                + ", declared graphics memory \(GraphicsBudget.mb(r.declaredBytes)) → \(GraphicsBudget.mb(r.declaredBytesAfter)) (\(bp.category.rawValue))"
        } catch {
            if !embedded { r.warnings.append(error.localizedDescription) }
        }
    }

    private static func dds(_ r: inout ModFileReport, url: URL, options: Options) {
        guard StudioFiles.size(url) <= Int64(StudioMemory.maxInMemoryResourceBytes),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), let t = DDSTexture.parse(data) else {
            r.summary = "DDS image"; r.warnings.append("Not a readable DDS file; preserved."); return
        }
        let before = t.chainBytes ?? (data.count - t.dataOffset)
        r.textureCount = 1; r.gpuBytes = before; r.gpuBytesAfter = before
        r.summary = "DDS texture \(t.width)×\(t.height) \(t.formatName), \(t.mipCount) mip(s)"
        // Dry run of the real reducer (nothing is written): exact sizes, including opaque DXT5 -> DXT1.
        if let red = try? DDSTextureReducer.reduce(data, name: r.path, policy: categoryPolicy(r.path, options)) {
            r.gpuBytesAfter = red.newBytes; r.reducibleTextures = 1
            r.details.append("-> " + red.summary)
        } else if case .keep(let why) = DDSTextureReducer.decide(t, name: r.path, dataBytes: data.count - t.dataOffset, policy: categoryPolicy(r.path, options)) {
            r.details.append("Kept: \(why)")
        }
    }

    private static func inspectResource(_ r: inout ModFileReport, url: URL, includeTextures: Bool) {
        let i = GTAResourceInspector.inspect(url)
        if r.summary.isEmpty { r.summary = (i.kind?.title ?? "Resource") + (i.header.map { " (RSC7 v\($0.version))" } ?? "") }
        r.details += i.facts.filter { !$0.0.hasPrefix("Pointers") }.map { "\($0.0): \($0.1)" }
        r.warnings += i.warnings
        r.dependencies += i.dependencies.map { "\($0.role.rawValue):\(MetaNames.assetName($0.hash))" }
        r.dependencies = Array(Set(r.dependencies)).sorted()
    }

    private static func rpf(_ f: StagedFile, report: ModFileReport, options: Options, availableFiles: Set<String>, work: URL, cancel: CancelFlag, depth: Int, notes: inout [String]) throws -> [ModFileReport] {
        var r = report
        guard let magic = RPF7ArchiveEditor.diagnoseMagic(f.url) else {
            r.warnings.append("Not an RPF7 archive or encrypted header; preserved."); return [r]
        }
        if magic == .swapped && !options.allowSwappedMagic {
            r.warnings.append("Header reads 7FPR (GTA V's own byte order) and 7FPR handling is turned off in Settings; the file is preserved.")
            return [r]
        }
        let editor: RPF7ArchiveEditor
        do { editor = try RPF7ArchiveEditor(url: f.url, workDirectory: work.appendingPathComponent("rpf-\(UUID().uuidString)"), allowSwappedMagic: options.allowSwappedMagic) }
        catch { r.warnings.append(error.localizedDescription); return [r] }
        defer { editor.cleanup() }
        let members = editor.walk().filter { $0.kind != .directory }
        r.summary = "RPF7 archive (\(magic == .swapped ? "7FPR, game byte order" : "RPF7 bytes, not the game's byte order")), \(members.count) file(s)"
        guard depth < RPFTexturePipeline.maxDepth else {
            if depth != inspectorDepth { r.warnings.append("Nested deeper than \(RPFTexturePipeline.maxDepth) archives; not opened.") }
            return [r]
        }
        var reports = [r]
        for n in members {
            if cancel.isSet { throw ZipError.cancelled }
            if n.encrypted != 0 { reports.append(ModFileReport(path: f.path + "/" + n.path, category: ModFileCategory.classify(n.path), bytes: Int64(n.storedLength), warnings: ["Encrypted member, preserved"])); continue }
            let tmp = work.appendingPathComponent("m-\(UUID().uuidString)-\(n.name)")
            do { try editor.extract(n, to: tmp) } catch { notes.append("\(f.path)/\(n.path): \(error.localizedDescription)"); continue }
            reports += try analyzeFile(StagedFile(path: f.path + "/" + n.path, url: tmp), options: options, availableFiles: availableFiles, work: work, cancel: cancel, depth: depth + 1, notes: &notes)
            try? FileManager.default.removeItem(at: tmp)
        }
        return reports
    }

    // MARK: Optimisation

    struct OptimizeResult {
        var outputURL: URL?
        var changedFiles: [String] = []
        var preservedFiles = 0
        var log: [String] = []
        var inputBytes: Int64 = 0, outputBytes: Int64 = 0
        /// Estimated texture memory (sum of mip chains) — computed from texture headers.
        var gpuBytesBefore = 0, gpuBytesAfter = 0
        /// Graphics memory the resources DECLARE in their RSC7 page flags: what the game allocates and what its
        /// "needs … MB of graphics memory" message is about. Texture dictionaries and RPF members only.
        var declaredBefore = 0, declaredAfter = 0
        var texturesSeen = 0, texturesReduced = 0
        /// Texture dictionaries above the graphics-memory budget before / still above it after; copies used.
        var overBudgetBefore = 0, overBudgetAfter = 0, alternativesUsed = 0
        /// One entry per file examined (packages and their members), with sizes measured on disk.
        var items: [ItemResult] = []
        /// Live counters (updated as files are processed).
        var filesProcessed = 0
        var bytesMeasured: Int64 = 0, bytesWritten: Int64 = 0
        /// Export verification against the original mod's functionality profile (nil when not run).
        var integrity: IntegrityReport? = nil
        /// Number of repair passes (originals restored for failing files, then rebuilt and re-verified).
        var repairAttempts = 0
        /// Top-level totals: sum of the original input file(s) and of the exported file(s), in bytes.
        var savedBytes: Int64 { inputBytes - outputBytes }
        var savedPercent: Double { inputBytes > 0 ? Double(savedBytes) / Double(inputBytes) * 100 : 0 }
        func count(_ s: ItemStatus) -> Int { items.filter { $0.status == s }.count }
    }

    enum ItemStatus: String, Codable { case optimized = "Optimized", partial = "Partially optimized", unchanged = "Unchanged", skipped = "Skipped", failed = "Failed",
                                       restored = "Original restored (optimised version failed verification)" }

    struct ItemResult: Identifiable, Codable {
        var id: String { path }
        let path: String
        let category: ModFileCategory
        var status: ItemStatus
        let bytesBefore: Int64
        var bytesAfter: Int64
        var method: String
        var notes: [String]
        let depth: Int
        let seconds: Double
        /// Texture dictionaries: estimated texture memory and declared (page-flag) graphics memory, before / after.
        var gpuBefore: Int? = nil, gpuAfter: Int? = nil
        var declaredBefore: Int? = nil, declaredAfter: Int? = nil
        /// Per-texture before/after properties, re-read from the written file.
        var textures: [TextureChange]? = nil
        /// Output passed its structural checks (or is byte-identical to the original).
        var verified: Bool { status != .failed }
        var saved: Int64 { bytesBefore - bytesAfter }
    }

    /// Writes an optimised copy of the mod into `outputDirectory`: a folder becomes a folder, a ZIP/OIV
    /// becomes a ZIP/OIV with the same layout, a single RPF/YTD becomes a single file. The input is
    /// never modified (its SHA-256 is checked before and after). Nothing is written when nothing changes.
    /// Optimises, then verifies the EXPORTED file against what the original mod needs (ModIntegrity, levels 1–4).
    /// Files whose optimised version breaks a requirement get their original restored and the mod is rebuilt and
    /// verified again (up to two repair passes). If it still fails, nothing is exported.
    static func optimize(_ input: URL, outputDirectory: URL, options: Options, cancel: CancelFlag = CancelFlag(), progress: @escaping Progress = { _ in }) throws -> OptimizeResult {
        // Every stage is journalled with this process's memory (diagnostics survive a termination).
        let job = StudioJob("Optimise \(input.lastPathComponent)", cancel: cancel)
        defer { job.finish() }
        var options = options
        let outerStage = options.onStage
        options.onStage = { st in try? job.begin(st.title); outerStage?(st) }
        defer { options.onStage?(.cleaning) }
        guard options.verifyExport else { return try optimizeOnce(input, outputDirectory: outputDirectory, options: options, cancel: cancel, progress: progress) }
        options.onStage?(.inspecting)
        progress("Recording what the mod contains and needs")
        let original: ModFunctionalityProfile
        do { original = try ModIntegrity.profile(input, options: options, cancel: cancel) }
        catch ZipError.cancelled { throw ZipError.cancelled }
        catch {
            var r = try optimizeOnce(input, outputDirectory: outputDirectory, options: options, cancel: cancel, progress: progress)
            r.log.append("⚠️ The original mod could not be profiled (\(error.localizedDescription)); export verification was not possible.")
            return r
        }
        var opts = options
        var result = try optimizeOnce(input, outputDirectory: outputDirectory, options: opts, cancel: cancel, progress: progress)
        var history: [String] = []
        for attempt in 0...2 {
            guard let out = result.outputURL else { break }
            options.onStage?(.validating)
            progress("Verifying the exported mod (reopened from scratch)")
            let exported = try ModIntegrity.profile(out, options: options, cancel: cancel, singleFileName: input.lastPathComponent)
            let report = ModIntegrity.verify(original: original, exported: exported, budget: options.budget)
            result.integrity = report
            result.repairAttempts = attempt
            if report.passed { break }
            let failing = report.failingPaths.subtracting(opts.preservePaths)
            history.append("Verification pass \(attempt + 1) failed: " + report.errors.prefix(8).map { "\($0.path.isEmpty ? "mod" : $0.path): \($0.message)" }.joined(separator: "; "))
            try? FileManager.default.removeItem(at: out)
            if failing.isEmpty || attempt == 2 {
                result.outputURL = nil
                result.outputBytes = result.inputBytes
                result.log += history
                result.log.append("❌ The optimised mod failed verification and could not be repaired safely; nothing was exported. Your original is unchanged.")
                return result
            }
            opts.preservePaths.formUnion(failing)
            progress("Restoring \(failing.count) original file(s) and rebuilding")
            let restored = opts.preservePaths
            result = try optimizeOnce(input, outputDirectory: outputDirectory, options: opts, cancel: cancel, progress: progress)
            result.log.insert("Repair: original restored for \(restored.sorted().joined(separator: ", ")) because the optimised version broke a requirement.", at: 0)
        }
        result.log = history + result.log
        if let r = result.integrity { result.log.append((r.passed ? "✅ " : "❌ ") + r.summary + " Purpose: \(r.purpose.rawValue).") }
        return result
    }

    /// Memory one file needs while it is optimised: archives and packages stream member by member; a resource
    /// is held inflated (twice: original + rebuilt) — sizes from its 16-byte header, never from reading it.
    static func memoryEstimate(_ f: StagedFile) -> OperationEstimate {
        let cat = ModFileCategory.classify(f.path)
        if cat == .archive || cat == .package { return .streamed(f.path, chunk: 8 << 20) }
        if let h = RSC7Header.read(url: f.url) { var e = OperationEstimate.resource(inflatedBytes: h.virtualSize); e.label = f.path; return e }
        let n = StudioFiles.size(f.url)
        return OperationEstimate(label: f.path, peakBytes: UInt64(max(0, min(n, 64 << 20))) * 2)
    }

    static func optimizeOnce(_ input: URL, outputDirectory: URL, options: Options, cancel: CancelFlag = CancelFlag(), progress: @escaping Progress = { _ in }) throws -> OptimizeResult {
        try StudioMemory.requireHeadroom(for: "starting optimization")
        let scoped = input.startAccessingSecurityScopedResource()
        defer { if scoped { input.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        var isDir: ObjCBool = false
        _ = fm.fileExists(atPath: input.path, isDirectory: &isDir)
        let before = isDir.boolValue ? nil : try StudioHash.sha256Hex(of: input)
        let work = try StudioFiles.makeWorkDirectory("ModOptimize")
        defer { StudioFiles.finishWorkDirectory(work) }
        var result = OptimizeResult()
        var notes: [String] = []
        options.onStage?(.readingArchives)
        let files = try stage(input, work: work, options: options, cancel: cancel, progress: progress, notes: &notes)
        result.log += notes
        var options = options
        options.onStage?(.calculatingMemory)
        if options.budget.useLowerResolutionAlternatives && options.budget.perFileBytes != nil {
            progress("Indexing texture dictionaries for lower-resolution copies")
            options.alternatives = TextureAlternativeIndex.build(files, work: work, maxExpandedBytes: options.maxExpandedBytes, cancel: cancel)
        }
        let staged = work.appendingPathComponent("out", isDirectory: true)
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)

        var replacedTop = Set<String>()
        options.onStage?(.optimizing)
        for f in files {
            if cancel.isSet { throw ZipError.cancelled }
            // Waits in safe pause (caches released first) when this process is close to its memory limit.
            _ = try MemoryGovernor.shared.waitUntilAdmitted(memoryEstimate(f), cancel: cancel, onPause: progress)
            let dst = staged.appendingPathComponent(f.path)
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            result.inputBytes += StudioFiles.size(f.url)
            if try optimizeFile(f, to: dst, options: options, work: work, depth: 0, cancel: cancel, progress: progress, result: &result) {
                replacedTop.insert(f.path)
            }
        }
        if let before, try StudioHash.sha256Hex(of: input) != before {
            throw YTDError("The original changed during processing; output discarded.")
        }
        if !isDir.boolValue { result.inputBytes = StudioFiles.size(input) }   // compare file to file, not extracted to packed
        guard !replacedTop.isEmpty else {
            result.outputBytes = result.inputBytes
            result.log.append("Nothing needed optimising with these settings; no output was written.")
            return result
        }
        // Preserved files must be byte-identical to their sources.
        for f in files where !replacedTop.contains(f.path) {
            guard try StudioHash.sha256Hex(of: staged.appendingPathComponent(f.path)) == (try StudioHash.sha256Hex(of: f.url)) else {
                throw YTDError("Integrity check failed for preserved file \(f.path); nothing was exported.")
            }
        }
        options.onStage?(.rebuilding)
        try fm.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let base = input.deletingPathExtension().lastPathComponent + "_optimized"
        let ext = input.pathExtension.lowercased()
        let out: URL
        if isDir.boolValue || ext == "zip" || ext == "oiv" {
            // Folders are exported as a ZIP with the same layout (iOS can save/share a file, not a folder).
            out = StudioFiles.uniqueURL(in: outputDirectory, name: base + "." + (isDir.boolValue ? "zip" : ext))
            let w = try ZipArchiveWriter(creating: out)
            for f in files { try w.add(path: f.path, file: staged.appendingPathComponent(f.path), compress: true) }
            _ = try w.finish()
        } else {
            out = StudioFiles.uniqueURL(in: outputDirectory, name: base + (ext.isEmpty ? "" : "." + ext))
            try fm.moveItem(at: staged.appendingPathComponent(files[0].path), to: out)
        }
        options.onStage?(.exporting)
        result.outputBytes = StudioFiles.size(out)
        if result.declaredBefore > 0 {
            if result.declaredAfter >= result.declaredBefore {
                result.log.append("⚠️ Graphics memory the game allocates was NOT reduced (\(GraphicsBudget.mb(result.declaredBefore)) declared by the texture dictionaries' page flags). A smaller file alone does not change this: set a texture size limit, a category limit or a graphics-memory budget in Settings ▸ Processing.")
            } else {
                result.log.append("Graphics memory the game allocates (declared by the RSC7 page flags): \(GraphicsBudget.mb(result.declaredBefore)) → \(GraphicsBudget.mb(result.declaredAfter)). Estimated texture memory: \(GraphicsBudget.mb(result.gpuBytesBefore)) → \(GraphicsBudget.mb(result.gpuBytesAfter)). Estimates, not in-game measurements.")
            }
        }
        if !isDir.boolValue && result.outputBytes >= result.inputBytes && result.gpuBytesAfter >= result.gpuBytesBefore && result.declaredAfter >= result.declaredBefore {
            // Not smaller on disk and no texture memory saved: the original is the better file.
            try? fm.removeItem(at: out)
            result.log.append("The rebuilt file was not smaller (\(result.outputBytes) vs \(result.inputBytes) bytes) and saved no texture memory; the original is kept and nothing was exported.")
            result.outputBytes = result.inputBytes
            return result
        }
        result.outputURL = out
        return result
    }

    /// Optimises one file into `dst`. Returns true when `dst` holds a changed (validated, not larger) file,
    /// false when it holds a byte-identical copy of the original. A failure in one file is recorded and the
    /// original is kept; it never stops the rest of the mod. Packages (ZIP/OIV) are expanded, their members
    /// optimised recursively and the package rebuilt with the same member paths, so an OIV's assembly.xml
    /// still refers to the same content/ files.
    static func optimizeFile(_ f: StagedFile, to dst: URL, options: Options, work: URL, depth: Int, cancel: CancelFlag,
                             progress: @escaping Progress, result: inout OptimizeResult) throws -> Bool {
        let fm = FileManager.default
        let cat = ModFileCategory.classify(f.path)
        let originalBytes = StudioFiles.size(f.url)
        var replaced = false
        var status = ItemStatus.unchanged
        var notes: [String] = []
        var method: [String] = []
        let started = Date()
        func fail(_ e: Error) { status = .failed; notes.append(e.localizedDescription) }
        var itemGPU: (Int, Int)? = nil, itemDeclared: (Int, Int)? = nil
        var itemTextures: [TextureChange]? = nil
        // Totals at entry: if this file's output is discarded, everything counted inside it is reverted.
        let mark = (gb: result.gpuBytesBefore, ga: result.gpuBytesAfter, db: result.declaredBefore, da: result.declaredAfter,
                    tr: result.texturesReduced, ob: result.overBudgetBefore, oa: result.overBudgetAfter, alt: result.alternativesUsed)

        if cancel.isSet { throw ZipError.cancelled }
        if options.preservePaths.contains(f.path) || (cat == .archive && options.preservePaths.contains { $0.hasPrefix(f.path + "/") }) {
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: f.url, to: dst)
            result.filesProcessed += 1; result.bytesMeasured += originalBytes; result.bytesWritten += originalBytes; result.preservedFiles += 1
            result.items.append(ItemResult(path: f.path, category: cat, status: .restored, bytesBefore: originalBytes, bytesAfter: originalBytes,
                                           method: "original kept", notes: ["the optimised version failed export verification, so the original is used"],
                                           depth: depth, seconds: 0))
            options.onItem?(result.items[result.items.count - 1])
            return false
        }
        result.filesProcessed += 1
        result.bytesMeasured += originalBytes
        progress("Optimising \(f.path)")
        switch cat {
        case .textureDictionary, .modelWithTextures:
            if cat == .modelWithTextures && !options.includeEmbeddedTextures { notes.append("embedded textures disabled in settings"); break }
            guard let data = try? Data(contentsOf: f.url, options: .mappedIfSafe) else { fail(YTDError("could not be read")); break }
            if let h = RSC7Header.read(data), h.virtualSize > StudioMemory.maxInMemoryResourceBytes {
                status = .skipped; notes.append("too large to open safely in this device's memory (\(h.virtualSize) bytes inflated)"); break
            }
            let doc: YTDDocument
            do { doc = try YTDDocument.open(url: f.url, data: data, allowEmbedded: cat == .modelWithTextures) }
            catch {
                if cat == .textureDictionary { status = .skipped; notes.append("not a PC/Legacy texture dictionary this app can parse (\(error.localizedDescription))") }
                else { notes.append("no embedded texture dictionary found") }
                break
            }
            let bp = budgetPlan(doc, path: f.path, options: options, embedded: cat == .modelWithTextures)
            let plan = bp.plan
            let before = bp.originalBytes
            let declBefore = doc.declaredGraphicsBytes
            var reasons: [String: String] = [:]
            for (t, d) in plan { if case .keep(let w) = d { reasons[t.name.lowercased()] = w } }
            result.gpuBytesBefore += before
            result.declaredBefore += declBefore
            itemGPU = (before, before); itemDeclared = (declBefore, declBefore)
            itemTextures = TextureChange.compare(doc, doc, reasons: reasons)
            result.texturesSeen += doc.textures.count
            let limit = options.budget.perFileBytes
            let reqBefore = bp.requiredBefore
            if let limit, reqBefore > limit { result.overBudgetBefore += 1 }
            let keptReasons = Set(plan.compactMap { if case .keep(let w) = $0.1 { return w }; return nil })
            let anyReduce = plan.contains(where: { if case .reduce = $0.1 { return true }; return false })
            guard anyReduce || bp.alternative != nil else {
                result.gpuBytesAfter += before
                // Nothing to downscale: a lossless page repack can still lower the declared memory when the
                // original layout wasted pages (pixel data untouched, validated by re-parsing).
                if cat == .textureDictionary, let repacked = try? doc.repackedWithoutChanges(),
                   let check = try? YTDDocument.open(url: f.url, data: repacked) {
                    do {
                        try repacked.write(to: dst, options: .atomic)
                        replaced = true; status = .optimized; method.append("page repack (lossless)")
                        result.declaredAfter += check.declaredGraphicsBytes
                        itemDeclared = (declBefore, check.declaredGraphicsBytes)
                        notes.append("declared graphics memory \(GraphicsBudget.mb(declBefore)) → \(GraphicsBudget.mb(check.declaredGraphicsBytes)) by removing unused page space; pixels unchanged")
                    } catch { result.declaredAfter += declBefore; notes.append("repack not written: \(error.localizedDescription)") }
                } else { result.declaredAfter += declBefore }
                if let limit, reqBefore > limit { result.overBudgetAfter += 1; notes.append("needs \(GraphicsBudget.mb(reqBefore)) of graphics memory, above the \(GraphicsBudget.mb(limit)) budget, and nothing could be reduced") }
                if !keptReasons.isEmpty { notes.append("all \(plan.count) texture(s) kept: " + keptReasons.sorted().joined(separator: "; ")) }
                break
            }
            do {
                var output: Data
                var reducedCount = 0
                if let alt = bp.alternative {
                    method.append("lower-resolution copy from the download")
                    notes.append("replaced by \(alt.path) (same \(doc.textures.count) texture names)")
                    result.alternativesUsed += 1
                    output = bp.doc.originalFile
                    reducedCount = doc.textures.count
                } else { output = data }
                if anyReduce {
                    let red = try studioAutoreleasepool { try bp.doc.reduceTextures(policy: bp.policy) }   // re-parses and validates its output
                    output = red.data
                    reducedCount = max(reducedCount, red.entries.filter(\.reduced).count)
                    method.append(red.entries.contains { $0.format.contains("→ DXT1") } ? "mip drop / resize / opaque DXT5→DXT1" : "mip drop / resize")
                    notes.append(red.summary)
                }
                // Recalculate from the written bytes: the output must parse and its estimate is the real "after".
                let check = try YTDDocument.open(url: f.url, data: output, allowEmbedded: cat == .modelWithTextures)
                guard check.textures.count == doc.textures.count,
                      Set(check.textures.map { $0.name.lowercased() }) == Set(doc.textures.map { $0.name.lowercased() }) else {
                    throw YTDError("rebuilt dictionary lost or renamed textures")
                }
                let after = GraphicsBudget.estimatedBytes(check)
                let declAfter = check.declaredGraphicsBytes
                try output.write(to: dst, options: .atomic)
                options.faultInjection?(f.path, dst)
                result.gpuBytesAfter += after
                result.declaredAfter += declAfter
                itemGPU = (before, after); itemDeclared = (declBefore, declAfter)
                itemTextures = TextureChange.compare(doc, check, reasons: reasons)
                // Verification: every texture planned for reduction must really have changed in the written file,
                // and the memory the game is told to allocate is reported separately from the file size.
                let planned = Set(plan.compactMap { item -> String? in if case .reduce = item.1 { return item.0.name.lowercased() }; return nil })
                let unchangedPlanned = (itemTextures ?? []).filter { planned.contains($0.name.lowercased()) && !$0.changed }
                if bp.alternative == nil, !unchangedPlanned.isEmpty {
                    throw YTDError("verification failed: \(unchangedPlanned.count) texture(s) planned for reduction are unchanged in the output (\(unchangedPlanned.prefix(3).map(\.name).joined(separator: ", ")))")
                }
                if declAfter < declBefore {
                    notes.append("declared graphics memory (what the game allocates) \(GraphicsBudget.mb(declBefore)) → \(GraphicsBudget.mb(declAfter))")
                } else {
                    notes.append("⚠️ declared graphics memory NOT reduced (\(GraphicsBudget.mb(declBefore))): " + (doc.repackBlocker() ?? "the smaller data still needs the same pages") + "; the game will report the same requirement for this file")
                }
                result.texturesReduced += reducedCount
                replaced = true
                status = reducedCount >= doc.textures.count ? .optimized : .partial
                let reqAfter = GraphicsBudget.requiredBytes(check)
                if let limit, reqBefore > limit {
                    if reqAfter > limit { result.overBudgetAfter += 1; notes.append("still \(GraphicsBudget.mb(reqAfter)) of graphics memory, above the \(GraphicsBudget.mb(limit)) budget") }
                    else { notes.append("graphics memory \(GraphicsBudget.mb(reqBefore)) → \(GraphicsBudget.mb(reqAfter)): fits the \(GraphicsBudget.mb(limit)) budget") }
                }
                if reducedCount < doc.textures.count, !keptReasons.isEmpty { notes.append("\(doc.textures.count - reducedCount) texture(s) preserved byte-for-byte: " + keptReasons.sorted().joined(separator: "; ")) }
            } catch {
                result.gpuBytesAfter += before
                result.declaredAfter += declBefore
                itemGPU = (before, before); itemDeclared = (declBefore, declBefore)
                itemTextures = TextureChange.compare(doc, doc, reasons: reasons)
                if let limit, reqBefore > limit { result.overBudgetAfter += 1 }
                fail(error); notes.append("original kept")
            }
        case .image where f.url.pathExtension.lowercased() == "dds":
            guard originalBytes <= Int64(StudioMemory.maxInMemoryResourceBytes),
                  let data = try? Data(contentsOf: f.url, options: .mappedIfSafe) else { status = .skipped; notes.append("could not be read or too large"); break }
            guard let t = DDSTexture.parse(data) else { status = .skipped; notes.append("not a valid DDS file (extension does not match contents)"); break }
            let before = t.chainBytes ?? (data.count - t.dataOffset)
            result.gpuBytesBefore += before; result.texturesSeen += 1
            do {
                if let red = try DDSTextureReducer.reduce(data, name: f.path, policy: categoryPolicy(f.path, options)) {
                    try red.data.write(to: dst, options: .atomic)
                    result.gpuBytesAfter += red.newBytes; result.texturesReduced += 1
                    replaced = true; status = .optimized; method.append("DDS"); notes.append(red.summary)
                } else {
                    result.gpuBytesAfter += before
                    if case .keep(let why) = DDSTextureReducer.decide(t, name: f.path, dataBytes: data.count - t.dataOffset, policy: categoryPolicy(f.path, options)) { notes.append(why) }
                }
            } catch { result.gpuBytesAfter += before; fail(error); notes.append("original kept") }
        case .archive:
            progress("Optimising archive \(f.path)")
            var o = RPFTexturePipeline.Options()
            o.allowSwappedMagic = options.allowSwappedMagic; o.policy = options.policy; o.includeEmbedded = options.includeEmbeddedTextures
            o.audio = options.audio
            let archivePath = f.path, opts = options
            o.policyFor = { member, doc in
                let path = archivePath + "/" + member
                var budget = opts.budget
                if (opts.fileMaxEdge[path] ?? -1) == 0 { budget.perFileBytes = nil; budget.categoryMaxEdge = [:] }
                return GraphicsBudget.decide(for: doc, path: path, base: basePolicy(path, opts), budget: budget).policy
            }
            let outDir = work.appendingPathComponent("rpf-\(UUID().uuidString)", isDirectory: true)
            defer { try? fm.removeItem(at: outDir) }
            do {
                let rep = try RPFTexturePipeline.optimize(f.url, outputDirectory: outDir, options: o, cancel: cancel) { progress($0) }
                let before = rep.scan.ytds.reduce(0) { $0 + $1.textures.reduce(0) { $0 + $1.bytes } }
                result.gpuBytesBefore += before
                result.gpuBytesAfter += before - rep.textureBytesSaved
                result.declaredBefore += rep.declaredGraphicsBefore
                result.declaredAfter += rep.declaredGraphicsBefore - rep.declaredGraphicsSaved
                itemGPU = (before, before - rep.textureBytesSaved)
                itemDeclared = (rep.declaredGraphicsBefore, rep.declaredGraphicsBefore - rep.declaredGraphicsSaved)
                let seen = rep.scan.ytds.reduce(0) { $0 + $1.textures.count }
                result.texturesSeen += seen
                result.texturesReduced += rep.reducedTextures
                let kept = Set(rep.scan.ytds.flatMap { $0.textures.compactMap(\.keepReason) })
                for y in rep.scan.ytds where y.parseError != nil { notes.append("\(y.path): kept — \(y.parseError!)") }
                for sk in rep.scan.skipped.prefix(20) { notes.append(sk) }
                notes += rep.audioNotes.prefix(40)
                if !rep.audioChanged.isEmpty {
                    let b = rep.audioChanged.reduce(0) { $0 + $1.before }, a = rep.audioChanged.reduce(0) { $0 + $1.after }
                    notes.append("\(rep.audioChanged.count) AWC audio container(s) rebuilt: \(GraphicsBudget.mb(b)) → \(GraphicsBudget.mb(a))")
                    method.append("AWC audio")
                }
                if let out = rep.outputURL {
                    try fm.moveItem(at: out, to: dst); replaced = true
                    status = rep.reducedTextures == seen ? .optimized : .partial
                    method.append("RPF rebuild")
                    notes.append("\(rep.reducedTextures) of \(seen) texture(s) reduced, rebuilt \(rep.rebuilt.joined(separator: ", "))")
                } else if !kept.isEmpty { notes.append("all \(seen) texture(s) kept: " + kept.sorted().joined(separator: "; ")) }
                else if seen == 0 { notes.append("no texture dictionaries inside (or members encrypted)") }
            } catch ZipError.cancelled { throw ZipError.cancelled }
            catch { fail(error); notes.append("original kept") }
        case .audio:
            guard options.audio.enabled else { notes.append("audio kept (Audio quality: Original)"); break }
            do {
                _ = try MemoryGovernor.shared.waitUntilAdmitted(AudioOptimizer.memoryEstimate(bytes: Int(originalBytes), label: f.path), cancel: cancel)
                let data = try Data(contentsOf: f.url, options: .mappedIfSafe)
                let a = AudioOptimizer.optimize(data, name: f.path, settings: options.audio)
                notes += a.notes
                if let out = a.data {
                    try out.write(to: dst, options: .atomic)
                    replaced = true; status = .optimized; method.append(f.url.pathExtension.lowercased() == "awc" ? "AWC rebuild" : "WAV rebuild")
                    for c in a.streams where c.changed {
                        notes.append(String(format: "stream 0x%08X: %@ %d Hz → %@ %d Hz, %@ → %@", c.id, c.codecBefore, c.rateBefore, c.codecAfter, c.rateAfter,
                                            GraphicsBudget.mb(c.bytesBefore), GraphicsBudget.mb(c.bytesAfter)))
                    }
                    notes += a.verification.prefix(20)
                }
            } catch ZipError.cancelled { throw ZipError.cancelled }
            catch { fail(error); notes.append("original kept") }
        case .package where depth < maxPackageDepth:
            do {
                replaced = try optimizePackage(f, to: dst, options: options, work: work, depth: depth, cancel: cancel, progress: progress, result: &result)
                if replaced { status = .optimized; method.append(f.url.pathExtension.lowercased() == "oiv" ? "OIV rebuild" : "ZIP rebuild") }
                else { notes.append("no member could be optimised") }
            }
            catch ZipError.cancelled { throw ZipError.cancelled }
            catch { fail(error); notes.append("original kept") }
        default:
            notes.append(cat == .plugin || cat == .script ? "code and configuration are never rewritten" : "no safe optimisation for this type")
        }

        // Lossless RSC7 recompression: the new stream must inflate to the identical resource bytes.
        if options.recompressResources, status != .failed, cat != .archive, cat != .package {
            let source = replaced ? dst : f.url
            // Header first (16 bytes): only RSC7 resources are mapped, never read into memory whole.
            if RSC7Header.read(url: source) != nil, let data = try? Data(contentsOf: source, options: .mappedIfSafe), RSC7Header.read(data) != nil {
                if let smaller = RSC7Recompressor.recompress(data) {
                    do {
                        try smaller.write(to: dst, options: .atomic)
                        if !replaced { status = .optimized }
                        replaced = true; method.append("lossless RSC7 recompression")
                    } catch { notes.append("recompression not written: \(error.localizedDescription)") }
                }
            }
        }

        // Never keep an output that is larger than the original file.
        if replaced, StudioFiles.size(dst) >= originalBytes, cat != .textureDictionary, cat != .modelWithTextures, cat != .image {
            notes.append("rebuilt file was not smaller (\(StudioFiles.size(dst)) vs \(originalBytes) bytes); original kept")
            replaced = false; status = .unchanged
        } else if replaced, StudioFiles.size(dst) > originalBytes,
                  (itemDeclared.map { $0.1 >= $0.0 } ?? true) && (itemGPU.map { $0.1 >= $0.0 } ?? true) {
            // Texture files: a graphics-memory saving is what matters, so a few bytes more on disk are accepted
            // when the declared or estimated memory went down; with no memory saving, a larger file is discarded.
            notes.append("rebuilt file was larger on disk (\(StudioFiles.size(dst)) vs \(originalBytes) bytes); original kept")
            replaced = false; status = .unchanged
        }
        if !replaced {
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: f.url, to: dst)
            result.preservedFiles += 1
            // The original is what is exported, so nothing counted for this file (or its members) was saved.
            result.gpuBytesAfter = mark.ga + (result.gpuBytesBefore - mark.gb)
            result.declaredAfter = mark.da + (result.declaredBefore - mark.db)
            result.texturesReduced = mark.tr
            result.overBudgetAfter = mark.oa + (result.overBudgetBefore - mark.ob)
            result.alternativesUsed = mark.alt
            if let g = itemGPU { itemGPU = (g.0, g.0) }
            if let d = itemDeclared { itemDeclared = (d.0, d.0) }
            if itemTextures != nil, cat != .archive, let data = try? Data(contentsOf: f.url, options: .mappedIfSafe),
               let doc = try? YTDDocument.open(url: f.url, data: data, allowEmbedded: cat == .modelWithTextures) {
                itemTextures = TextureChange.compare(doc, doc, reasons: Dictionary(doc.textures.map { ($0.name.lowercased(), "original kept") }, uniquingKeysWith: { a, _ in a }))
            }
            if status == .optimized || status == .partial { status = .unchanged }
            if cat == .package {
                // Members optimised inside a package that was not rebuilt are not in the output.
                let prefix = f.path + "/"
                for i in result.items.indices where result.items[i].path.hasPrefix(prefix) && (result.items[i].status == .optimized || result.items[i].status == .partial) {
                    result.items[i].status = .unchanged
                    result.items[i].bytesAfter = result.items[i].bytesBefore
                    result.items[i].notes.append("package was not rebuilt, so the original member is kept")
                }
                result.changedFiles.removeAll { $0.hasPrefix(prefix) }
            }
        } else {
            result.changedFiles.append(f.path)
        }
        let outBytes = StudioFiles.size(dst)
        result.bytesWritten += outBytes
        var item = ItemResult(path: f.path, category: cat, status: status, bytesBefore: originalBytes, bytesAfter: outBytes,
                              method: method.joined(separator: " + "), notes: notes, depth: depth,
                              seconds: Date().timeIntervalSince(started))
        item.gpuBefore = itemGPU?.0; item.gpuAfter = itemGPU?.1
        item.declaredBefore = itemDeclared?.0; item.declaredAfter = itemDeclared?.1
        item.textures = itemTextures
        result.items.append(item)
        options.onItem?(item)
        if !notes.isEmpty { result.log.append("\(f.path): " + (status == .optimized || status == .partial ? "" : "\(status.rawValue.lowercased()) — ") + notes.joined(separator: "; ")) }
        return replaced
    }

    /// Expands a nested ZIP/OIV, optimises its members and, when any changed, writes a rebuilt package to
    /// `dst` after validating it: same member list, preserved members byte-identical, OIV assembly still parses.
    private static func optimizePackage(_ f: StagedFile, to dst: URL, options: Options, work: URL, depth: Int, cancel: CancelFlag,
                                        progress: @escaping Progress, result: inout OptimizeResult) throws -> Bool {
        let fm = FileManager.default
        let zip = try ZipArchiveReader(url: f.url)
        let declared = zip.entries.reduce(UInt64(0)) { $0 + $1.uncompressedSize }
        guard declared <= options.maxExpandedBytes else { throw YTDError("expands to \(declared) bytes, above the safety limit") }
        let isOIV = f.url.pathExtension.lowercased() == "oiv"
        if isOIV { _ = try OIVPackage.open(f.url) }   // refuse to rebuild a package whose assembly does not parse
        progress("Opening package \(f.path)")
        let root = work.appendingPathComponent("pkg-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let inDir = root.appendingPathComponent("in", isDirectory: true)
        let outDir = root.appendingPathComponent("out", isDirectory: true)
        let members = zip.entries.filter { !$0.isDirectory }
        let preservedBefore = result.preservedFiles
        var changed = Set<String>()
        var staged: [(path: String, src: URL, out: URL)] = []
        for e in members {
            if cancel.isSet { throw ZipError.cancelled }
            guard StudioFiles.isSafeRelativePath(e.path) else { throw YTDError("unsafe member path \(e.path)") }
            let src = inDir.appendingPathComponent(e.path), out = outDir.appendingPathComponent(e.path)
            try zip.extract(e, to: src, cancel: cancel)
            try fm.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
            if try optimizeFile(StagedFile(path: f.path + "/" + e.path, url: src), to: out, options: options, work: work,
                                depth: depth + 1, cancel: cancel, progress: progress, result: &result) {
                changed.insert(e.path)
            }
            staged.append((e.path, src, out))
        }
        // Members are counted at the package level only, so the totals match what the user sees.
        result.preservedFiles = preservedBefore
        guard !changed.isEmpty else { return false }
        for m in staged where !changed.contains(m.path) {
            guard try StudioHash.sha256Hex(of: m.out) == (try StudioHash.sha256Hex(of: m.src)) else {
                throw YTDError("integrity check failed for \(m.path)")
            }
        }
        progress("Rebuilding \(f.path)")
        let w = try ZipArchiveWriter(creating: dst)
        for m in staged { try w.add(path: m.path, file: m.out, compress: true) }
        _ = try w.finish()
        let check = try ZipArchiveReader(url: dst)
        guard check.entries.filter({ !$0.isDirectory }).map(\.path) == staged.map(\.path) else {
            try? fm.removeItem(at: dst); throw YTDError("rebuilt package has a different member list")
        }
        if isOIV {
            let rebuilt = try OIVPackage.open(dst).0, original = try OIVPackage.open(f.url).0
            guard rebuilt.operations.count == original.operations.count,
                  rebuilt.missingSources().count == original.missingSources().count else {
                try? fm.removeItem(at: dst); throw YTDError("rebuilt OIV no longer resolves its content files")
            }
        }
        result.log.append("\(f.path): rebuilt with \(changed.count) optimised member(s), \(staged.count - changed.count) unchanged")
        return true
    }

}
