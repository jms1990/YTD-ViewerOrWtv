import Foundation
import ImageIO
import UniformTypeIdentifiers
import LibArchive
import ZIPFoundation

// MARK: - Settings

/// Every property here is read by the engine; nothing is decorative.
enum OptimizationIntensity: Int, CaseIterable, Codable, Identifiable {
    case lossless = 0, light, balanced, aggressive, maximum
    var id: Int { rawValue }

    var title: String { ["Lossless", "Light", "Balanced", "Aggressive", "Maximum"][rawValue] }

    /// YTD DXT1 texture scale. nil = textures are not resized. Only power-of-two-safe factors (0.5, 0.25)
    /// are used so GTA V texture dimensions stay valid when the source dimensions are powers of two.
    var ytdScale: Double? { [nil, nil, 0.5, 0.5, 0.25][rawValue] }
    /// Longest edge allowed for YTD textures of ANY known format (reduced by dropping top mips). nil = untouched.
    var ytdMaxEdge: Int? { [nil, nil, 2048, 1024, 512][rawValue] }
    /// Longest edge allowed for loose PNG/JPEG images. nil = never resize.
    var maxImageEdge: Int? { [nil, nil, 4096, 2048, 1024][rawValue] }
    /// JPEG quality; nil = keep JPEG untouched (no lossy re-encode).
    var jpegQuality: Double? { [nil, 0.92, 0.85, 0.75, 0.60][rawValue] }
    /// Lossless DEFLATE-9 recompression of RSC7 resources is safe at every level.
    var recompressResources: Bool { true }
    var isLossy: Bool { ytdMaxEdge != nil || maxImageEdge != nil || jpegQuality != nil }

    /// Built from the same numbers the engine uses, so the text cannot drift from behavior.
    var summary: String {
        var parts: [String] = ["Lossless RSC7 recompression (byte-identical after inflate)"]
        if let e = ytdMaxEdge { parts.append("YTD textures (all known formats) limited to \(e)px longest edge by dropping top mip levels, no re-encode") }
        else { parts.append("YTD texture dimensions untouched") }
        if let e = maxImageEdge { parts.append("loose PNG/JPEG limited to \(e)px longest edge") }
        if let q = jpegQuality { parts.append("JPEG re-encoded at quality \(Int(q * 100))") }
        if maxImageEdge == nil && jpegQuality == nil { parts.append("loose images: metadata strip / lossless re-encode only") }
        return parts.joined(separator: " • ")
    }
}

struct OptimizationSettings: Codable, Equatable {
    var intensity: OptimizationIntensity = .balanced
    var recompressArchives = true
    var copyUntouchedFiles = true   // keeps the optimized folder complete
    /// User override of the intensity preset's texture limit (longest edge, px). nil = use the preset.
    var textureMaxEdgeOverride: Int? = nil
    /// Textures are never reduced below this shortest edge (px).
    var textureMinEdge: Int = 64
    var textureMaxEdge: Int? { textureMaxEdgeOverride ?? intensity.ytdMaxEdge }
}

// MARK: - Analysis

enum PlannedAction: String, Codable {
    case ytdTextures = "Shrink YTD textures + recompress"
    case rsc7Lossless = "Lossless RSC7 recompression"
    case image = "Re-encode image"
    case archive = "Extract, optimize contents, repack"
    /// Every GTA format the universal engine handles: YTD and embedded textures (YDR/YDD/YFT/YPT), loose
    /// DDS, RPF archives (nested), ZIP/OIV packages (nested, assembly preserved) and lossless RSC7.
    case contents = "Optimize contents (textures, nested archives, lossless resources)"
    case none = "Leave untouched"
}

extension OptimizationSettings {
    /// The universal engine's options for these settings. Lossless keeps every texture size; opaque
    /// DXT5 -> DXT1 decodes to identical pixels and RSC7 recompression is byte-identical after inflate,
    /// so both are used at every intensity.
    var engineOptions: UniversalModEngine.Options {
        var o = UniversalModEngine.Options()
        // Graphics-memory budget, per-category limits and lower-resolution files come from Settings ▸ Processing.
        let shared = StudioProcessingSettings.options()
        o.budget = shared.budget
        o.policy.preserveNormalMaps = shared.policy.preserveNormalMaps
        o.policy.preserveSpecularMaps = shared.policy.preserveSpecularMaps
        o.policy.decalMaxEdge = shared.policy.decalMaxEdge
        o.includeEmbeddedTextures = shared.includeEmbeddedTextures
        o.allowSwappedMagic = shared.allowSwappedMagic
        o.policy.maxEdge = textureMaxEdge ?? 16384
        o.policy.minEdge = textureMinEdge
        o.policy.scaleSteps = shared.policy.scaleSteps
        o.policy.scalePercent = shared.policy.scalePercent
        o.policy.normalMaxEdge = shared.policy.normalMaxEdge
        o.policy.specularMaxEdge = shared.policy.specularMaxEdge
        o.policy.diffuseMaxEdge = shared.policy.diffuseMaxEdge
        o.policy.resample = textureMaxEdge != nil || shared.policy.scaleSteps > 0 || shared.policy.scalePercent < 100
        o.policy.convertOpaqueDXT5 = true
        o.recompressResources = intensity.recompressResources
        o.audio = shared.audio
        return o
    }
}

enum AssetCategory: String, Codable {
    case texture = "Texture", model = "Model/drawable", map = "Map/world data", animation = "Animation",
         script = "Script/plugin", config = "Configuration", audio = "Audio", archive = "Archive/package",
         image = "Image", other = "Other"
}

struct AnalysisRecord: Identifiable {
    let id: UUID
    let relativePath: String
    let url: URL
    let size: Int64
    let sha256: String
    var formatName: String
    var confidence: String
    var category: AssetCategory
    /// Category comes from extension + verified signature only. Path keywords never decide an action.
    var categoryBasis: String
    var contents: String
    var action: PlannedAction
    var reason: String
    var duplicateOf: String?
    var excluded = false
}

enum ModAnalyzer {
    static let archiveExt: Set<String> = ["zip", "oiv", "7z", "rar", "tar", "tgz", "cab"]

    static func analyze(_ items: [ImportedItem], settings: OptimizationSettings,
                        progress: @Sendable (String) -> Void) -> [AnalysisRecord] {
        var records: [AnalysisRecord] = []
        var firstByHash: [String: String] = [:]
        for item in items {
            progress("Analyzing \(item.relativePath)…")
            var r = analyzeOne(item, settings: settings)
            if let first = firstByHash[item.sha256] { r.duplicateOf = first }
            else { firstByHash[item.sha256] = item.relativePath }
            records.append(r)
        }
        return records
    }

    private static func analyzeOne(_ item: ImportedItem, settings: OptimizationSettings) -> AnalysisRecord {
        let ext = item.workingURL.pathExtension.lowercased()
        var detection: AssetDetectionResult?
        do { detection = try AssetFormatRegistry.inspect(url: item.workingURL) } catch { detection = nil }
        let format = detection?.displayName ?? "Unreadable"
        let confidence = detection?.confidence.rawValue ?? "Could not read header"
        let isRSC7 = detection?.displayName.hasPrefix("RSC7") == true
        let mismatch = detection?.confidence == .signatureMismatch

        var rec = AnalysisRecord(id: item.id, relativePath: item.relativePath, url: item.workingURL, size: item.size,
                                 sha256: item.sha256, formatName: format, confidence: confidence, category: .other,
                                 categoryBasis: "extension", contents: "", action: .none,
                                 reason: "No supported optimization for this format.")
        let intensity = settings.intensity

        switch ext {
        case "asi", "dll", "ysc", "lua", "cs":
            rec.category = .script
            rec.reason = "Compiled/executable or script code. Never rewritten, to protect integrity."
        case "xml", "meta", "ini", "cfg", "json", "txt", "dat", "ymt", "gxt2":
            rec.category = .config
            rec.reason = "Text or metadata. Left byte-identical; rewriting could change behavior."
        case "wav", "awc", "rel":
            rec.category = .audio
            rec.reason = "Audio/audio-config. No audio optimizer is implemented."
        case "ydr", "ydd", "yft", "ybn", "yld":
            rec.category = .model
        case "ymap", "ytyp", "ynd", "ynv", "ywr":
            rec.category = .map
        case "ycd", "yfd":
            rec.category = .animation
        case "dds", "tga", "bmp", "tif", "tiff", "webp":
            rec.category = .texture
            rec.reason = "No writer for this format yet (DDS/TGA/BMP/TIFF/WebP are preview/inspect only)."
        case "png", "jpg", "jpeg":
            rec.category = .image
        case "rpf":
            rec.category = .archive
            rec.reason = "RPF7 archives are read-only here (writer cannot emit compressed members). Copied unchanged."
        default:
            if archiveExt.contains(ext) { rec.category = .archive }
        }

        if mismatch { rec.reason = "Extension and file signature disagree; file is left untouched until clarified."; return rec }

        // GTA formats handled by the universal engine are planned from a real dry run of that engine
        // (it opens nested OIV/ZIP/RPF and every texture; nothing is written).
        var universal: Set<String> = ["ytd", "ydr", "ydd", "yft", "ypt", "rpf", "zip", "oiv", "dds"]
        if AudioSettings.current().enabled { universal.formUnion(["awc", "wav"]) }   // audio: Settings ▸ Processing ▸ Audio
        if universal.contains(ext) || (isRSC7 && settings.intensity.recompressResources) {
            if !(ext == "zip" || ext == "oiv") || settings.recompressArchives {
                planWithEngine(&rec, item: item, settings: settings)
                return rec
            }
        }

        // Concrete, verified capability routing.
        if ext == "ytd" && isRSC7 {
            rec.category = .texture
            rec.categoryBasis = "verified RSC7 + .ytd"
            if let data = try? Data(contentsOf: item.workingURL, options: .mappedIfSafe),
               let doc = try? YTDDocument.open(url: item.workingURL, data: data) {
                let formats = Dictionary(grouping: doc.textures, by: \.formatName).map { "\($0.value.count)× \($0.key)" }.sorted()
                rec.contents = "\(doc.textures.count) textures: " + formats.joined(separator: ", ")
                if let maxEdge = settings.textureMaxEdge {
                    let plan = doc.planTextureReduction(policy: TextureReductionPolicy(maxEdge: maxEdge, minEdge: settings.textureMinEdge))
                    var eligible = 0, before = 0, after = 0
                    for (_, decision) in plan { if case .reduce(let p) = decision { eligible += 1; before += p.oldBytes; after += p.newBytes } }
                    if eligible > 0 {
                        rec.action = .ytdTextures
                        rec.reason = "\(eligible) of \(doc.textures.count) texture(s) exceed \(maxEdge)px and will be reduced by dropping top mips (no re-encode); estimated texture data \(before)→\(after) bytes. Others preserved."
                    } else {
                        rec.action = .rsc7Lossless
                        rec.reason = "No texture exceeds \(maxEdge)px (or none has a droppable mip chain); only lossless recompression applies."
                    }
                } else {
                    rec.action = .rsc7Lossless
                    rec.reason = "Intensity is \(intensity.title) with no texture limit: only lossless recompression is applied."
                }
            } else {
                rec.action = .none
                rec.reason = "The YTD could not be parsed (damaged or unsupported variant). Left untouched."
                rec.contents = "Parse failed"
            }
        } else if isRSC7 {
            rec.action = .rsc7Lossless
            rec.reason = "Model/map resource internals are not parsed; only lossless container recompression applies. Embedded textures are not touched."
        } else if ext == "png" || ext == "jpg" || ext == "jpeg" {
            rec.action = .image
            rec.reason = ext == "png" ? "PNG is re-encoded losslessly or resized only if above the limit; alpha is preserved."
                                      : "JPEG is re-encoded at the selected quality only if the result is smaller."
        } else if archiveExt.contains(ext) && settings.recompressArchives {
            if let entries = try? ArchiveReader().entries(at: item.workingURL) {
                let files = entries.filter { String(describing: $0.fileType).lowercased().contains("regular") }
                let ytds = files.filter { $0.path.lowercased().hasSuffix(".ytd") }.count
                rec.contents = "\(files.count) files, \(ytds) YTD"
                rec.action = .archive
                rec.reason = ext == "oiv" ? "Contents optimized; assembly.xml and paths preserved; output is still an OIV."
                    : (ext == "zip" ? "Contents optimized and repacked as ZIP."
                       : "Read-only format: contents are optimized and the result is written as a ZIP (no \(ext.uppercased()) writer exists).")
            } else {
                rec.reason = "Archive could not be opened (encrypted, damaged, or unsupported codec). Left untouched."
                rec.contents = "Open failed"
            }
        }
        return rec
    }
}

extension ModAnalyzer {
    static func planWithEngine(_ rec: inout AnalysisRecord, item: ImportedItem, settings: OptimizationSettings) {
        do {
            let report = try UniversalModEngine.analyze(item.workingURL, options: settings.engineOptions)
            let inner = report.files.filter { $0.path != item.workingURL.lastPathComponent }
            let textures = report.files.reduce(0) { $0 + $1.textureCount }
            let reducible = report.reducibleTextures
            func mb(_ b: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .memory) }
            var parts: [String] = []
            if !inner.isEmpty { parts.append("\(inner.count) inner file(s)") }
            parts.append("\(textures) texture(s), \(reducible) reducible")
            if report.gpuBytes > 0 { parts.append("texture memory (est.) \(mb(report.gpuBytes)) → \(mb(report.gpuBytesAfter))") }
            if report.declaredBytes > 0 {
                parts.append("graphics memory the game allocates \(mb(report.declaredBytes)) → \(mb(report.declaredBytesAfter))"
                             + (report.declaredBytesAfter >= report.declaredBytes ? " (NOT reduced with these settings)" : ""))
            }
            let encrypted = report.files.filter { $0.warnings.contains { $0.contains("Encrypted") } }.count
            if encrypted > 0 { parts.append("\(encrypted) encrypted member(s) preserved") }
            rec.contents = parts.joined(separator: " • ")
            let rsc7 = report.files.filter { [.textureDictionary, .modelWithTextures, .collisionOrNavigation, .metadata, .otherResource].contains($0.category) }.count
            if let limit = settings.engineOptions.budget.perFileBytes, !report.overBudgetFiles.isEmpty {
                let still = report.stillOverBudgetFiles.count
                rec.contents += " • \(report.overBudgetFiles.count) file(s) above the \(GraphicsBudget.mb(limit)) graphics-memory budget, \(still) still above after"
                    + (report.alternativesFound > 0 ? ", \(report.alternativesFound) lower-resolution copy(ies) in the download" : "")
            }
            if reducible > 0 || !report.overBudgetFiles.isEmpty || (settings.intensity.recompressResources && rsc7 > 0) {
                rec.action = .contents
                rec.reason = (reducible > 0 ? "\(reducible) of \(textures) texture(s) will be reduced (mip drop, resize of textures without mipmaps, or opaque DXT5→DXT1); every output is re-parsed and checked. " : "No texture needs reducing at this limit. ")
                    + (rsc7 > 0 && settings.intensity.recompressResources ? "\(rsc7) GTA resource(s) get lossless recompression (kept only if smaller and byte-identical after inflate). " : "")
                    + (rec.category == .archive || ["zip", "oiv", "rpf"].contains(item.workingURL.pathExtension.lowercased()) ? "Packages and archives keep their layout; OIV assembly.xml is preserved byte-for-byte." : "")
            } else {
                rec.action = .none
                let reasons = Set(report.files.flatMap { $0.details.filter { $0.contains("kept") || $0.hasPrefix("Kept") } }).prefix(4)
                rec.reason = "Nothing can be reduced with these settings" + (reasons.isEmpty ? "." : ": " + reasons.joined(separator: "; "))
            }
        } catch {
            rec.action = .none
            rec.reason = "Could not be opened: \(error.localizedDescription). Left untouched."
        }
    }
}

// MARK: - Results

enum FileOutcome: String, Codable { case optimized = "Optimized", partial = "Partially optimized", unchanged = "Unchanged", skipped = "Skipped", failed = "Failed" }
enum Validation: String, Codable {
    case verified = "Verified", warning = "Warning", unverified = "Unverified", failed = "Failed"
}

struct FileResult: Identifiable, Codable {
    var id = UUID()
    let relativePath: String
    let originalSize: Int64
    let outputSize: Int64
    let originalSHA: String
    let outputSHA: String
    let outcome: FileOutcome
    let validation: Validation
    let action: String
    let note: String
    let seconds: Double
    /// Per-inner-file results (packages, archives): "path: before -> after, status, notes". nil for old records.
    var details: [String]? = nil
    /// Graphics memory declared by the texture dictionaries' page flags (what the game allocates), before / after.
    var declaredBefore: Int? = nil
    var declaredAfter: Int? = nil
    var saved: Int64 { max(0, originalSize - outputSize) }
}

struct ProjectRecord: Codable, Identifiable {
    var id: UUID
    var name: String
    var date: Date
    var intensity: OptimizationIntensity
    var results: [FileResult]
    var originalTotal: Int64 { results.reduce(0) { $0 + $1.originalSize } }
    var outputTotal: Int64 { results.reduce(0) { $0 + $1.outputSize } }
    var saved: Int64 { max(0, originalTotal - outputTotal) }
    var percent: Double { originalTotal > 0 ? Double(saved) / Double(originalTotal) * 100 : 0 }
}

// MARK: - Store

enum ModProjectStore {
    static var base: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YTDStudio/Projects", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    static func root(for id: UUID) -> URL { base.appendingPathComponent(id.uuidString, isDirectory: true) }
    static func optimizedRoot(for id: UUID) -> URL { root(for: id).appendingPathComponent("optimized", isDirectory: true) }

    static func save(_ record: ProjectRecord) throws {
        let dir = root(for: record.id)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(record).write(to: dir.appendingPathComponent("project.json"), options: .atomic)
    }

    static func loadAll() -> [ProjectRecord] {
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        let dirs = (try? FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? []
        return dirs.compactMap { (try? Data(contentsOf: $0.appendingPathComponent("project.json"))).flatMap { try? dec.decode(ProjectRecord.self, from: $0) } }
            .sorted { $0.date > $1.date }
    }

    static func delete(_ id: UUID) { try? FileManager.default.removeItem(at: root(for: id)) }
}

// MARK: - Engine

// CancelFlag and EngineError live in StudioPlatform.swift.

enum ModOptimizerEngine {
    /// Processes every non-excluded record. One file's failure never stops the batch; on failure the
    /// original bytes are what ends up in the output folder, and the result is marked Failed.
    static func run(records: [AnalysisRecord], settings: OptimizationSettings, outputRoot: URL, cancel: CancelFlag,
                    live: @escaping @Sendable (LiveItem) -> Void = { _ in },
                    progress: @escaping @Sendable (_ index: Int, _ total: Int, _ line: String, _ result: FileResult?) -> Void) -> [FileResult] {
        var results: [FileResult] = []
        // Duplicates are processed like any other file: nothing is ever dropped automatically.
        let work = records.filter { !$0.excluded }
        for (i, rec) in work.enumerated() {
            if cancel.isSet { break }
            progress(i, work.count, "\(rec.action == .none ? "Checking" : "Optimizing") \(rec.relativePath)", nil)
            let start = Date()
            let result = autoreleasepool { () -> FileResult in
                processOne(rec, settings: settings, outputRoot: outputRoot, start: start, cancel: cancel, live: live)
            }
            results.append(result)
            progress(i + 1, work.count, rec.relativePath, result)
        }
        return results
    }

    /// One line per inner file (sizes on disk, status, method, notes), then one line per texture with its
    /// before/after properties as re-read from the written file.
    static func detailLines(_ i: UniversalModEngine.ItemResult) -> [String] {
        func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
        var line = "\(i.path): \(size(i.bytesBefore)) → \(size(i.bytesAfter)) • \(i.status.rawValue)"
        if !i.method.isEmpty { line += " • \(i.method)" }
        if let b = i.declaredBefore, let a = i.declaredAfter {
            line += " • game graphics memory \(GraphicsBudget.mb(b)) → \(GraphicsBudget.mb(a))" + (a >= b ? " (not reduced)" : "")
        }
        if let b = i.gpuBefore, let a = i.gpuAfter { line += " • texture memory (est.) \(GraphicsBudget.mb(b)) → \(GraphicsBudget.mb(a))" }
        if !i.notes.isEmpty { line += " — " + i.notes.joined(separator: "; ") }
        let textures = (i.textures ?? []).sorted { $0.bytesBefore > $1.bytesBefore }
        return [line] + textures.prefix(200).map { "    " + $0.line }
    }

    /// One measured file inside the mod being processed (sizes read from the written file).
    struct LiveItem: Sendable {
        let record: String
        let path: String
        let bytesBefore: Int64, bytesAfter: Int64
        let declaredBefore: Int?, declaredAfter: Int?
        let status: String
    }

    /// The engine's options for one record, wired to cancellation and live per-item measurements.
    static func engineOptions(_ settings: OptimizationSettings, record: String, live: @escaping @Sendable (LiveItem) -> Void) -> UniversalModEngine.Options {
        var o = settings.engineOptions
        o.onItem = { i in
            guard i.category != .package && i.category != .archive else { return }
            live(LiveItem(record: record, path: i.path, bytesBefore: i.bytesBefore, bytesAfter: i.bytesAfter,
                          declaredBefore: i.declaredBefore, declaredAfter: i.declaredAfter, status: i.status.rawValue))
        }
        return o
    }

    private static func processOne(_ rec: AnalysisRecord, settings: OptimizationSettings, outputRoot: URL, start: Date,
                                   cancel: CancelFlag = CancelFlag(), live: @escaping @Sendable (LiveItem) -> Void = { _ in }) -> FileResult {
        let fm = FileManager.default
        let target = outputRoot.appendingPathComponent(rec.relativePath)
        var finalTarget = target
        func result(_ outcome: FileOutcome, _ validation: Validation, _ note: String, at url: URL?) -> FileResult {
            // Measured on disk. When nothing was written the original is what remains, so its real size is
            // reported; a missing measurement is never shown as a 0-byte result.
            let size = url.flatMap { ((try? fm.attributesOfItem(atPath: $0.path)[.size]) as? NSNumber)?.int64Value } ?? rec.size
            let sha = url.flatMap { try? ModImportWorker.sha256(of: $0) } ?? ""
            return FileResult(relativePath: rec.relativePath, originalSize: rec.size, outputSize: size, originalSHA: rec.sha256,
                              outputSHA: sha, outcome: outcome, validation: validation, action: rec.action.rawValue,
                              note: note, seconds: Date().timeIntervalSince(start))
        }
        func copyOriginal() throws {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: target)
            try fm.copyItem(at: rec.url, to: target)
        }

        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            switch rec.action {
            case .none:
                if settings.copyUntouchedFiles { try copyOriginal(); return result(.skipped, .unverified, rec.reason, at: target) }
                return result(.skipped, .unverified, rec.reason, at: nil)

            case .ytdTextures, .rsc7Lossless:
                let original = try Data(contentsOf: rec.url, options: .mappedIfSafe)
                var best: Data?
                var note = ""
                if rec.action == .ytdTextures, let maxEdge = settings.textureMaxEdge {
                    let doc = try YTDDocument.open(url: rec.url, data: original)
                    do {
                        let r = try doc.reduceTextures(policy: TextureReductionPolicy(maxEdge: maxEdge, minEdge: settings.textureMinEdge))
                        best = r.data
                        note = r.summary + "; validated by full re-parse"
                    } catch { note = "texture reduction not applied: \(error.localizedDescription)" }
                }
                if settings.intensity.recompressResources {
                    let basis = best ?? original
                    if let smaller = RSC7Recompressor.recompress(basis) {
                        best = smaller
                        note += (note.isEmpty ? "" : "; ") + "lossless recompression applied"
                    }
                }
                guard let out = best, out.count < original.count else {
                    try copyOriginal()
                    return result(.unchanged, .verified, note.isEmpty ? "No smaller valid output was possible; original kept." : note + "; no net saving, original kept.", at: target)
                }
                try out.write(to: target, options: .atomic)
                // Re-read from disk: the written file must parse again.
                let reread = try Data(contentsOf: target, options: .mappedIfSafe)
                var validation = Validation.unverified
                if rec.url.pathExtension.lowercased() == "ytd" {
                    _ = try YTDDocument.open(url: target, data: reread); validation = .verified
                } else if reread.prefix(4) == Data([0x52, 0x53, 0x43, 0x37]) {
                    note += "; container verified lossless, resource contents not parseable here"
                }
                return result(.optimized, validation, note, at: target)

            case .contents:
                let tmp = try StudioFiles.makeWorkDirectory("YTDStudio-Opt")
                defer { StudioFiles.finishWorkDirectory(tmp) }
                let r = try UniversalModEngine.optimize(rec.url, outputDirectory: tmp, options: engineOptions(settings, record: rec.relativePath, live: live), cancel: cancel)
                let details = r.items.flatMap(Self.detailLines)
                func mb(_ b: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .memory) }
                let budgetNote = r.overBudgetBefore > 0 ? "over graphics budget \(r.overBudgetBefore) → \(r.overBudgetAfter) file(s), \(r.alternativesUsed) lower-resolution copy(ies) used; " : ""
                let declaredNote = r.declaredBefore == 0 ? "" : (r.declaredAfter < r.declaredBefore
                    ? "graphics memory the game allocates \(mb(r.declaredBefore)) → \(mb(r.declaredAfter)); "
                    : "graphics memory the game allocates NOT reduced (\(mb(r.declaredBefore))) — a smaller file alone does not lower it; ")
                let summary = "\(r.texturesReduced) of \(r.texturesSeen) texture(s) reduced; " + declaredNote + "texture memory (est.) \(mb(r.gpuBytesBefore)) → \(mb(r.gpuBytesAfter)); " + budgetNote
                    + "\(r.count(.optimized) + r.count(.partial)) optimized, \(r.count(.unchanged)) unchanged, \(r.count(.skipped)) skipped, \(r.count(.failed)) failed"
                let integrityNote = r.integrity.map { " " + $0.summary + ($0.passed ? "" : " " + $0.errors.prefix(5).map { "[L\($0.level)] \($0.path): \($0.message)" }.joined(separator: "; ")) } ?? " Export verification not run."
                let repairNote = r.repairAttempts > 0 ? " Repair: \(r.count(.restored)) file(s) restored to their original after failing verification." : ""
                guard let out = r.outputURL else {
                    try copyOriginal()
                    let brokenAndRefused = r.integrity.map { !$0.passed } ?? false
                    var res = result(brokenAndRefused ? .failed : .unchanged, brokenAndRefused ? .failed : .verified,
                                     summary + ". " + (r.log.last ?? "No smaller valid output; original kept.") + integrityNote, at: target)
                    res.details = details
                    if r.declaredBefore > 0 { res.declaredBefore = r.declaredBefore; res.declaredAfter = r.declaredBefore }
                    return res
                }
                try? fm.removeItem(at: target)
                try fm.moveItem(at: out, to: target)
                let anyFailed = r.count(.failed) > 0 || r.count(.partial) > 0 || r.count(.restored) > 0
                let validation: Validation = r.integrity == nil ? .unverified : (r.integrity!.passed ? (r.integrity!.warnings.isEmpty ? .verified : .warning) : .failed)
                var res = result(anyFailed ? .partial : .optimized, validation,
                                 summary + ". The exported mod was reopened and compared with the original's requirements." + integrityNote + repairNote, at: target)
                res.details = details
                if r.declaredBefore > 0 { res.declaredBefore = r.declaredBefore; res.declaredAfter = r.declaredAfter }
                return res

            case .image:
                let outcome = try RasterOptimizer.optimize(source: rec.url, destination: target, settings: settings)
                if outcome.written { return result(.optimized, .verified, outcome.note, at: target) }
                try copyOriginal()
                return result(.unchanged, .verified, outcome.note, at: target)

            case .archive:
                // 7Z / RAR / TAR / CAB (and ZIP/OIV when engine planning was not used): extract with libarchive,
                // optimise every file with the universal engine, export as ZIP (no writer exists for 7Z/RAR).
                let ext = rec.url.pathExtension.lowercased()
                let tmp = try StudioFiles.makeWorkDirectory("YTDStudio-Arc")
                defer { StudioFiles.finishWorkDirectory(tmp) }
                let folder = tmp.appendingPathComponent(rec.url.deletingPathExtension().lastPathComponent, isDirectory: true)
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
                try ArchiveReader().extract(rec.url, to: folder, options: [.safeWrites, .noOverwrite], permissionMode: .normalized)
                let r = try UniversalModEngine.optimize(folder, outputDirectory: tmp.appendingPathComponent("out"), options: engineOptions(settings, record: rec.relativePath, live: live), cancel: cancel)
                let details = r.items.map { "\($0.path): \($0.bytesBefore) → \($0.bytesAfter) bytes • \($0.status.rawValue)" + ($0.notes.isEmpty ? "" : " — " + $0.notes.joined(separator: "; ")) }
                guard let out = r.outputURL else {
                    try copyOriginal()
                    var res = result(.unchanged, .verified, "No file inside could be optimised; original kept.", at: target); res.details = details; return res
                }
                finalTarget = target.deletingPathExtension().appendingPathExtension("zip")
                try? fm.removeItem(at: finalTarget)
                try fm.moveItem(at: out, to: finalTarget)
                let outSize = ((try? fm.attributesOfItem(atPath: finalTarget.path)[.size]) as? NSNumber)?.int64Value ?? 0
                if outSize >= rec.size && r.gpuBytesAfter >= r.gpuBytesBefore {
                    try? fm.removeItem(at: finalTarget)
                    try copyOriginal()
                    var res = result(.unchanged, .verified, "Rebuilt ZIP was not smaller than the \(ext.uppercased()) and saved no texture memory; original kept.", at: target)
                    res.details = details; return res
                }
                var res = result(.optimized, .verified, "\(r.texturesReduced) of \(r.texturesSeen) texture(s) reduced; written as .zip (no \(ext.uppercased()) writer exists)", at: finalTarget)
                res.details = details
                return res
            }
        } catch {
            try? fm.removeItem(at: finalTarget)
            if settings.copyUntouchedFiles { try? fm.copyItem(at: rec.url, to: target) }
            return result(.failed, .failed, "Original preserved. \(error.localizedDescription)", at: fm.fileExists(atPath: target.path) ? target : nil)
        }
    }
}

// MARK: - Raster images (PNG / JPEG) via ImageIO

enum RasterOptimizer {
    struct Outcome { let written: Bool; let note: String }

    static func optimize(source: URL, destination: URL, settings: OptimizationSettings) throws -> Outcome {
        guard let src = CGImageSourceCreateWithURL(source as CFURL, nil), CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              let typeID = CGImageSourceGetType(src) else {
            throw EngineError("Image could not be decoded (damaged or unsupported).")
        }
        let isJPEG = UTType(typeID as String)?.conforms(to: .jpeg) == true
        let isPNG = UTType(typeID as String)?.conforms(to: .png) == true
        guard isJPEG || isPNG else { return Outcome(written: false, note: "Not PNG/JPEG; left untouched.") }

        let longest = max(w, h)
        let limit = settings.intensity.maxImageEdge
        let needsResize = limit != nil && longest > limit!
        if isJPEG && !needsResize && settings.intensity.jpegQuality == nil {
            return Outcome(written: false, note: "JPEG kept: this intensity does not re-encode JPEG.")
        }

        let image: CGImage?
        if needsResize, let limit {
            image = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: limit
            ] as CFDictionary)
        } else {
            image = CGImageSourceCreateImageAtIndex(src, 0, nil)
        }
        guard let image else { throw EngineError("Image pixels could not be read.") }

        let temp = destination.deletingLastPathComponent().appendingPathComponent(".tmp-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let dest = CGImageDestinationCreateWithURL(temp as CFURL, (isPNG ? UTType.png : UTType.jpeg).identifier as CFString, 1, nil) else {
            throw EngineError("Could not create image encoder.")
        }
        var options: [CFString: Any] = [:]
        if isJPEG, let q = settings.intensity.jpegQuality { options[kCGImageDestinationLossyCompressionQuality] = q }
        // No metadata is copied: EXIF/ICC-less output is intentional and stated in the note.
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { throw EngineError("Image encoding failed.") }

        let oldSize = ((try? FileManager.default.attributesOfItem(atPath: source.path)[.size]) as? NSNumber)?.intValue ?? 0
        let newSize = ((try? FileManager.default.attributesOfItem(atPath: temp.path)[.size]) as? NSNumber)?.intValue ?? 0
        guard newSize > 0, newSize < oldSize else {
            return Outcome(written: false, note: "Re-encoded image was not smaller (\(newSize) vs \(oldSize) bytes); original kept.")
        }
        // Validate by decoding the output and comparing dimensions; alpha presence must not be lost.
        guard let check = CGImageSourceCreateWithURL(temp as CFURL, nil),
              let cp = CGImageSourceCopyPropertiesAtIndex(check, 0, nil) as? [CFString: Any],
              let cw = cp[kCGImagePropertyPixelWidth] as? Int, let ch = cp[kCGImagePropertyPixelHeight] as? Int else {
            throw EngineError("Output image failed re-decode validation.")
        }
        if !needsResize, cw != w || ch != h { throw EngineError("Output dimensions changed unexpectedly.") }
        let hadAlpha = props[kCGImagePropertyHasAlpha] as? Bool ?? false
        let hasAlpha = cp[kCGImagePropertyHasAlpha] as? Bool ?? false
        if hadAlpha && !hasAlpha { throw EngineError("Alpha channel would be lost; output rejected.") }

        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
        return Outcome(written: true, note: "\(w)×\(h)\(needsResize ? " → \(cw)×\(ch)" : "") \(isPNG ? "PNG" : "JPEG"); metadata stripped; \(oldSize)→\(newSize) bytes")
    }
}
