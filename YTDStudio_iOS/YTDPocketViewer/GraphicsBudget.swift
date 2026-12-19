import Foundation

// Graphics-memory budgets for texture dictionaries, per-category size limits, and the "use the download's
// lower-resolution files" workflow (the on-device equivalent of what the PC helper's `import-oiv --use`
// is described as doing in the game's own error message: replace an oversized texture dictionary with
// the smaller copy shipped in the same download, and only downscale when no such copy exists).
//
// Estimates: a texture's graphics memory is the size of its stored mip chain, computed from width,
// height, format block size and mip count (TextureFormatInfo.chainBytes). Driver alignment/padding is
// not included because it is not documented for the game's renderer; the figures are labelled "est.".

enum TextureUseCategory: String, CaseIterable, Codable, Identifiable {
    case vehicle = "Vehicles", ped = "Peds / characters", bloodDecal = "Blood & decals",
         environment = "Environment / map", weapon = "Weapons", effects = "Effects / particles", other = "Other"
    var id: String { rawValue }

    /// Classified from the file's path inside the mod (folder and file names), never from contents.
    static func classify(_ path: String) -> TextureUseCategory {
        let p = path.lowercased().replacingOccurrences(of: "\\", with: "/")
        let name = ((p as NSString).lastPathComponent as NSString).deletingPathExtension
        func any(_ keys: [String]) -> Bool { keys.contains { p.contains($0) } }
        if any(["blood", "decal", "fxdecal", "splat", "gore", "wound", "bullet_hole", "bullethole"]) { return .bloodDecal }
        if any(["/weapons", "weapon", "w_pi_", "w_ar_", "w_sg_", "w_sb_", "w_mg_", "w_sr_", "w_lr_", "w_me_", "w_ex_"]) || name.hasPrefix("w_") { return .weapon }
        if any(["vehicles.rpf", "/vehicles/", "vehshare", "vehicle", "/cars/", "/bikes/"]) { return .vehicle }
        if any(["peds.rpf", "streamedpeds", "/peds/", "componentpeds", "mp_m_", "mp_f_", "player_zero", "player_one", "player_two"])
            || name.hasPrefix("a_m_") || name.hasPrefix("a_f_") || name.hasPrefix("s_m_") || name.hasPrefix("s_f_") || name.hasPrefix("u_m_") || name.hasPrefix("ig_") { return .ped }
        if any(["levels/gta5", "/maps/", "/props/", "terrain", "/_citye", "/_cityw", "hills", "country", "/interiors/", "/dlc_int"]) { return .environment }
        if any(["ptfx", "particle", "/effects/", "explosion", "/vfx", "_fx_", "fxfire"]) || p.hasSuffix(".ypt") || name.hasPrefix("fx_") { return .effects }
        return .other
    }
}

struct GraphicsBudget: Equatable {
    /// Largest estimated graphics memory allowed for one texture dictionary (YTD or embedded). nil = no limit.
    var perFileBytes: Int? = nil
    /// Longest-edge limit per category; missing = the general limit applies.
    var categoryMaxEdge: [TextureUseCategory: Int] = [:]
    /// Replace an over-budget dictionary with a smaller copy of the same file found elsewhere in the import.
    var useLowerResolutionAlternatives = true

    /// Automatic budget: 1/48 of this device's RAM, clamped to 32–256 MB. A heuristic, not the game's own
    /// limit (which its error message does not state); Settings shows the formula.
    /// When the port has refused a file for graphics memory (PortFileMemoryRule, learned on the Black Port screen),
    /// the learned per-file limit is used when it is lower: a file the port refused must not pass as "within budget".
    static var automaticBytes: Int {
        let ram = Double(ProcessInfo.processInfo.physicalMemory)
        let heuristic = Int(min(256.0, max(32.0, ram / 48 / 1_048_576)) * 1_048_576)
        return min(heuristic, PortFileMemoryRule.current().targetBytes ?? Int.max)
    }

    /// What a budget is checked against: the larger of the texture estimate and the graphics memory the
    /// file DECLARES in its page flags (what the game allocates). Embedded dictionaries share their declared
    /// segment with model buffers that are never changed, so only their texture estimate is used.
    static func requiredBytes(_ doc: YTDDocument) -> Int {
        doc.isEmbedded ? estimatedBytes(doc) : max(estimatedBytes(doc), doc.declaredGraphicsBytes)
    }
    static func requiredBytes(_ doc: YTDDocument, after plan: [(YTDTexture, TextureReduction.Decision)]) -> Int {
        doc.isEmbedded ? estimatedBytes(after: plan) : max(estimatedBytes(after: plan), doc.predictedDeclaredGraphics(after: plan))
    }

    static func estimatedBytes(_ doc: YTDDocument) -> Int { doc.textures.reduce(0) { $0 + ($1.estimatedGPUBytes ?? $1.data.count) } }

    /// Estimated bytes after applying `plan` (kept textures count at their current size).
    static func estimatedBytes(after plan: [(YTDTexture, TextureReduction.Decision)]) -> Int {
        plan.reduce(0) { acc, item in
            switch item.1 {
            case .reduce(let p):
                let fmt = p.convert ? TextureReduction.dxt1 : item.0.format
                return acc + (TextureFormatInfo.chainBytes(format: fmt, width: p.newWidth, height: p.newHeight, mips: p.newMips) ?? p.newBytes)
            case .keep: return acc + (item.0.estimatedGPUBytes ?? item.0.data.count)
            }
        }
    }

    struct Decision {
        var policy: TextureReductionPolicy
        let category: TextureUseCategory
        /// Estimated texture memory before / after.
        let before: Int
        let after: Int
        /// Budget figure (see requiredBytes) before / after.
        let requiredBefore: Int
        let requiredAfter: Int
        /// nil when no budget is set.
        let fits: Bool?
    }

    /// The policy to use for one dictionary: the category limit first, then the longest-edge limit is
    /// halved until the estimate fits the budget (never below the user's minimum edge, never below 64 px).
    static func decide(for doc: YTDDocument, path: String, base: TextureReductionPolicy, budget: GraphicsBudget) -> Decision {
        var p = base
        let category = TextureUseCategory.classify(path)
        if let e = budget.categoryMaxEdge[category] { p.maxEdge = min(p.maxEdge, e) }
        let before = estimatedBytes(doc)
        var plan = doc.planTextureReduction(policy: p)
        var required = requiredBytes(doc, after: plan)
        if let limit = budget.perFileBytes, required > limit {
            let largest = doc.textures.map { max($0.width, $0.height) }.max() ?? 0
            var edge = min(p.maxEdge, largest)
            while required > limit && edge > max(64, p.minEdge) {
                edge = max(64, edge / 2)
                p.maxEdge = edge
                plan = doc.planTextureReduction(policy: p)
                required = requiredBytes(doc, after: plan)
            }
        }
        return Decision(policy: p, category: category, before: before, after: estimatedBytes(after: plan),
                        requiredBefore: requiredBytes(doc), requiredAfter: required,
                        fits: budget.perFileBytes.map { required <= $0 })
    }

    static func mb(_ b: Int) -> String { String(format: "%.1f MB", Double(b) / 1_048_576) }
}

/// Every texture dictionary found anywhere in an import (loose, inside ZIP/OIV packages, nested), indexed by
/// file name. Used to find the lower-resolution copies a download ships next to the full-size one.
struct TextureAlternativeIndex {
    struct Candidate {
        let path: String
        let url: URL
        /// Budget figure of this copy (GraphicsBudget.requiredBytes).
        let estimatedBytes: Int
        let maxEdge: Int
        let textureNames: Set<String>
        /// lowercased texture name -> (width, height, format)
        var textures: [String: TextureSignature] = [:]
    }
    struct TextureSignature: Equatable { let width: Int; let height: Int; let format: UInt32 }

    static func signatures(_ doc: YTDDocument) -> [String: TextureSignature] {
        var out: [String: TextureSignature] = [:]
        for t in doc.textures where out[t.name.lowercased()] == nil { out[t.name.lowercased()] = TextureSignature(width: t.width, height: t.height, format: t.format) }
        return out
    }

    /// Folders that hold the game's original files or an uninstaller: a copy there is NOT a lower-resolution
    /// version of the mod, and using it would silently remove the mod's look (the vanilla file has the same
    /// texture names and is usually smaller).
    static let excludedFolderWords = ["uninstall", "uninstaller", "remove", "removal", "original", "originals", "vanilla", "backup",
                                      "backups", "default", "stock", "restore", "unmodded", "orig", "revert"]
    /// Folder/file words that label a copy as the download's lower-resolution variant.
    static let lowResolutionWords = ["low", "lower", "lowres", "low-res", "low_res", "lite", "light", "performance", "potato", "lq", "sd",
                                     "small", "half", "optimized", "optimised", "mobile", "ios", "256", "512", "1k", "1024", "2k", "2048", "low resolution", "lower resolution"]

    static func pathWords(_ path: String) -> [String] {
        let folders = path.lowercased().replacingOccurrences(of: "\\", with: "/").split(separator: "/").dropLast().map(String.init)
        return folders.flatMap { f in [f] + f.split(whereSeparator: { " _-.()[]".contains($0) }).map(String.init) }
    }

    /// Why `c` must not replace `original` at `path`, or nil when it is a usable lower-resolution copy.
    static func rejection(_ c: Candidate, forPath path: String, original: [String: TextureSignature]) -> String? {
        let words = pathWords(c.path)
        if let w = words.first(where: { excludedFolderWords.contains($0) }) { return "in a '\(w)' folder (original game or uninstall files), not used" }
        guard Set(c.textures.keys) == Set(original.keys) else { return "different texture names, not used" }
        guard words.contains(where: { lowResolutionWords.contains($0) }) else { return "not labelled as a lower-resolution version (folder name), not used" }
        for (name, o) in original {
            guard let n = c.textures[name] else { return "texture \(name) missing, not used" }
            if TextureFormatInfo.hasAlpha(o.format) != TextureFormatInfo.hasAlpha(n.format) { return "texture \(name) has different transparency (\(TextureFormatInfo.name(o.format)) vs \(TextureFormatInfo.name(n.format))), not used" }
            if n.width > o.width || n.height > o.height { return "texture \(name) is larger than the original, not used" }
            if n.width * o.height != n.height * o.width { return "texture \(name) has a different aspect ratio, not used" }
        }
        return nil
    }
    private(set) var byName: [String: [Candidate]] = [:]
    var count: Int { byName.values.reduce(0) { $0 + $1.count } }

    static func build(_ files: [UniversalModEngine.StagedFile], work: URL, maxExpandedBytes: UInt64, cancel: CancelFlag) -> TextureAlternativeIndex {
        var index = TextureAlternativeIndex()
        let root = work.appendingPathComponent("alternatives", isDirectory: true)
        func add(path: String, url: URL) {
            guard StudioFiles.size(url) <= Int64(StudioMemory.maxInMemoryResourceBytes),
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  (RSC7Header.read(data)?.virtualSize ?? Int.max) <= StudioMemory.maxInMemoryResourceBytes,
                  let doc = try? YTDDocument.open(url: url, data: data) else { return }
            let c = Candidate(path: path, url: url, estimatedBytes: GraphicsBudget.requiredBytes(doc),
                              maxEdge: doc.textures.map { max($0.width, $0.height) }.max() ?? 0,
                              textureNames: Set(doc.textures.map { $0.name.lowercased() }),
                              textures: signatures(doc))
            index.byName[((path as NSString).lastPathComponent).lowercased(), default: []].append(c)
        }
        func walk(_ path: String, _ url: URL, depth: Int) {
            if cancel.isSet { return }
            let ext = url.pathExtension.lowercased()
            if ext == "ytd" { add(path: path, url: url); return }
            guard (ext == "zip" || ext == "oiv"), depth < UniversalModEngine.maxPackageDepth,
                  let zip = try? ZipArchiveReader(url: url),
                  zip.entries.reduce(UInt64(0), { $0 + $1.uncompressedSize }) <= maxExpandedBytes else { return }
            let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            for e in zip.entries where !e.isDirectory && StudioFiles.isSafeRelativePath(e.path) {
                let lower = e.path.lowercased()
                guard lower.hasSuffix(".ytd") || lower.hasSuffix(".zip") || lower.hasSuffix(".oiv") else { continue }
                let u = dir.appendingPathComponent(e.path)
                guard (try? zip.extract(e, to: u, cancel: cancel)) != nil else { continue }
                walk(path + "/" + e.path, u, depth: depth + 1)
            }
        }
        for f in files { walk(f.path, f.url, depth: 0) }
        return index
    }

    /// The best replacement for an over-budget dictionary: another copy of the same file name that is labelled
    /// as the download's lower-resolution version, has exactly the same texture names (so every reference still
    /// resolves), the same transparency per texture, no larger dimensions, and a smaller requirement. Prefers the
    /// largest copy that fits the budget; otherwise the smallest (which is then downscaled further).
    func alternative(forPath path: String, original: YTDDocument, currentBytes: Int, budget: Int) -> Candidate? {
        let name = ((path as NSString).lastPathComponent).lowercased()
        let sig = Self.signatures(original)
        let pool = (byName[name] ?? []).filter { $0.path != path && $0.estimatedBytes < currentBytes && Self.rejection($0, forPath: path, original: sig) == nil }
        if let fit = pool.filter({ $0.estimatedBytes <= budget }).max(by: { $0.estimatedBytes < $1.estimatedBytes }) { return fit }
        return pool.min { $0.estimatedBytes < $1.estimatedBytes }
    }

    /// Other copies of the same file that were looked at and refused, with the reason (reported, never used).
    func rejected(forPath path: String, original: YTDDocument) -> [String] {
        let name = ((path as NSString).lastPathComponent).lowercased()
        let sig = Self.signatures(original)
        return (byName[name] ?? []).filter { $0.path != path }.compactMap { c in Self.rejection(c, forPath: path, original: sig).map { "\(c.path) (\($0))" } }
    }
}
