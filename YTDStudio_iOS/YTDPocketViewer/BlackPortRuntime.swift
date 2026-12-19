import Foundation

// "Black Port GTA V — iOS Runtime": a memory model of how the GTA V iOS port (the WebAssembly-based native port,
// gta5-ios-port, MIT) loads a mod's textures. No public project named "Black Port" was found; the model is built
// from that port's published source and every input is a setting, so a port that behaves differently can be
// described, or calibrated from its own log (BlackPortLog).
//
// Sources (MIT, read from the public forks HoopersSkyy/gta5-ios-port and Amiruddin9/gta5-ios-port):
//   MetalRenderer/MRShaders.mm  mapFormat: BC kept as blocks when the GPU samples BC (iOS 16.4+ and
//                               supportsBCTextureCompression); otherwise BC1 → ASTC 4×4 (16-byte blocks),
//                               BC2/BC3/BC7 → RGBA8, BC4 → R8, BC5 → RG8; DXGI formats without an entry → RGBA8.
//   MetalRenderer/MRRenderer.mm texture create: GPU bytes per level; textures of ≥ 512×512 texels with ≥ 2 mips lose
//                               their largest level where BC is decoded (PG_BIG_MIP_SKIP, default since v1.4.3);
//                               Lite build: every texture > 128×128. Upload: PGDecodeBC returns a decoded copy of the
//                               uploaded level; a busy texture's upload is copied once more (frameAlloc).
//   EngineHost.c                memory limit = os_proc_available_memory + footprint (or Settings › Memory cap);
//                               engine video memory = limit − 1800 MB (min 640), halved where BC is decoded.
// Nothing here reads the game's memory: iOS does not allow one app to read another's.

struct BlackPortRuntime: Codable, Equatable {
    /// The game's memory limit in MB (what iOS lets the port use, or its Memory cap).
    var limitMB: Int
    /// The GPU samples BC textures directly (no CPU decode).
    var gpuReadsBC: Bool
    /// BC1 goes to the GPU as ASTC 4×4 where BC is decoded (Apple2+ GPUs: every supported iPhone).
    var astcBC1 = true
    /// Largest-level skip for textures of at least side² texels where BC is decoded (0 = off). Port default 512.
    var bigMipSkipSide = 512
    /// "Ultra Performance" (Lite) preset: every decoded texture larger than 128×128 loses its largest level.
    var lite = false
    /// Resources loading at the same time (the engine runs on 2 cores here: nativeEngineCores). An assumption.
    var concurrentLoads = 2
    /// Where the values came from, shown to the user.
    var source = "estimated from this device"

    /// Memory the port leaves for the rest of the game (EngineHost.c: pg_video_memory).
    static let gameReserveMB = 1800

    /// The video memory the engine plans its textures with (EngineHost.c: pg_video_memory).
    var engineVideoMemoryMB: Int {
        let textures = limitMB > Self.gameReserveMB + 640 ? limitMB - Self.gameReserveMB : 640
        return max(640, gpuReadsBC ? textures : textures / 2)
    }
    /// Effective texture allocation ceiling after the port's BC-decode adjustment.
    /// When BC is decoded to ASTC/RGBA, EngineHost halves the video-memory allowance; using the
    /// unhalved process headroom here would make Balanced/Aggressive budgets up to 2× too generous.
    /// This is the port's modeled texture ceiling, not free memory remaining after base-game textures.
    var textureHeadroomMB: Int { engineVideoMemoryMB }
    var bcDecoded: Bool { !gpuReadsBC }

    /// From this device. The limit is an estimate: YTD Studio sees its own limit, not the game's (both run under
    /// the same app limit inside LiveContainer, so it is the closest available figure). Calibrate from a log.
    static func estimated(_ d: DeviceProfile = .current()) -> BlackPortRuntime {
        let ram = Int(d.physicalMemory >> 20)
        // iOS gives one app roughly half to two thirds of RAM; with the increased-memory entitlement about 60–70 %.
        // Without a measurement, 60 % of RAM is used (stated as an estimate in the UI).
        // YTD Studio's own process headroom is deliberately NOT used here: it is not a
        // measurement of Black Port's separate runtime or GPU allocation.
        let limit = ram * 60 / 100
        return BlackPortRuntime(limitMB: max(1024, limit), gpuReadsBC: d.supportsBC ?? false,
                                source: "estimated at 60% of \(d.displayName)'s \(ram) MB physical RAM — calibrate from a Black Port log or set the limit manually")
    }
}

/// How one texture is held at run time.
struct TextureRuntimeCost: Codable, Equatable {
    enum Path: String, Codable { case nativeBC = "kept as BC blocks", astc = "BC1 → ASTC 4×4", decoded = "decoded on the CPU", uncompressed = "uncompressed" }
    let name: String
    let format: UInt32
    let width: Int, height: Int, mips: Int
    let path: Path
    /// Stored mip chain (what the engine counts and what the file carries before compression).
    let storedBytes: Int
    /// Levels on the GPU (after the largest-level skip) and their bytes.
    let gpuLevels: Int
    let topLevelSkipped: Bool
    let gpuBytes: Int
    /// Temporary CPU memory while the largest uploaded level is converted and copied.
    let transientBytes: Int
    /// GPU bytes per texel of the runtime format (ASTC 4×4 = 1, BC1 native = 0.5, RGBA8 = 4…).
    let runtimeBytesPerTexel: Double
    /// Largest measured share of transparent texels (0 when not measured). Set by the estimator from the profile.
    var transparency: Double = 0
    var gpuToStored: Double { storedBytes > 0 ? Double(gpuBytes) / Double(storedBytes) : 0 }
}

enum BlackPortMemoryModel {
    static let dxt1: UInt32 = 0x3154_5844, dxt3: UInt32 = 0x3354_5844, dxt5: UInt32 = 0x3554_5844
    static let bc7: UInt32 = 0x2037_4342, ati1: UInt32 = 0x3149_5441, ati2: UInt32 = 0x3249_5441

    /// Runtime storage of one texel block / texel: (block-compressed, bytes per block or texel).
    static func runtimeLayout(_ format: UInt32, _ rt: BlackPortRuntime) -> (path: TextureRuntimeCost.Path, block: Bool, bytes: Double) {
        switch format {
        case dxt1: return rt.gpuReadsBC ? (.nativeBC, true, 8) : (rt.astcBC1 ? (.astc, true, 16) : (.decoded, false, 4))
        case dxt3, dxt5, bc7: return rt.gpuReadsBC ? (.nativeBC, true, 16) : (.decoded, false, 4)
        case ati1: return rt.gpuReadsBC ? (.nativeBC, true, 8) : (.decoded, false, 1)
        case ati2: return rt.gpuReadsBC ? (.nativeBC, true, 16) : (.decoded, false, 2)
        case 28, 50: return (.uncompressed, false, 1)             // A8, L8 → R8
        case 51: return (.uncompressed, false, 2)                 // A8L8 → RG8
        default: return (.uncompressed, false, 4)                 // 32-bit; 16-bit formats have no Metal entry → RGBA8
        }
    }

    static func levelBytes(_ w: Int, _ h: Int, block: Bool, bytes: Double) -> Int {
        block ? ((w + 3) / 4) * ((h + 3) / 4) * Int(bytes) : Int(Double(w * h) * bytes)
    }

    static func cost(name: String, format: UInt32, width: Int, height: Int, mips: Int, rt: BlackPortRuntime) -> TextureRuntimeCost {
        let mips = max(1, mips)
        let stored = (0..<mips).reduce(0) { $0 + (TextureFormatInfo.levelBytes(format: format, width: max(1, width >> $1), height: max(1, height >> $1)) ?? 0) }
        let l = runtimeLayout(format, rt)
        let decodes = l.path == .decoded || l.path == .astc
        // MRRenderer.mm: skippable = sampled 2D, mips ≥ 2, not A8, half size ≥ 4; only where BC is not native.
        let skippable = mips >= 2 && format != 28 && (width >> 1) >= 4 && (height >> 1) >= 4 && !rt.gpuReadsBC
        let texels = width * height
        let skip = skippable && ((rt.lite && texels > 128 * 128) || (rt.bigMipSkipSide > 0 && texels >= rt.bigMipSkipSide * rt.bigMipSkipSide)) ? 1 : 0
        var gpu = 0, largest = 0
        for level in skip..<mips {
            let b = levelBytes(max(1, width >> level), max(1, height >> level), block: l.block, bytes: l.bytes)
            gpu += b; largest = max(largest, b)
        }
        // Decoded/ASTC: the converted copy of the level plus its upload copy; native/uncompressed: the upload copy.
        let transient = decodes ? 2 * largest : largest
        let perTexel = l.block ? l.bytes / 16 : l.bytes
        return TextureRuntimeCost(name: name, format: format, width: width, height: height, mips: mips, path: l.path,
                                  storedBytes: stored, gpuLevels: mips - skip, topLevelSkipped: skip == 1, gpuBytes: gpu,
                                  transientBytes: transient, runtimeBytesPerTexel: perTexel)
    }
}

/// The run-time cost of one file of the mod.
struct FileRuntimeCost: Codable, Identifiable {
    var id: String { path }
    let path: String
    let role: BloodRole?
    /// 1. Archive storage: the file as stored (compressed resource).
    let archiveBytes: Int
    /// The engine's own allocation for the resource (RSC7 system + graphics segments).
    let engineSystemBytes: Int, engineGraphicsBytes: Int
    /// 3. GPU texture memory on this runtime.
    let gpuBytes: Int
    /// 2+4. CPU memory while it loads: compressed read + inflated resource + the largest texture conversion.
    let loadTransientBytes: Int
    let textures: [TextureRuntimeCost]
    /// Resident estimate: engine allocation + GPU textures (upper bound: assumes the engine keeps its copy).
    var residentBytes: Int { engineSystemBytes + engineGraphicsBytes + gpuBytes }
    var peakBytes: Int { residentBytes + loadTransientBytes }
    /// The file's graphics figure in YTD Studio's measure: the larger of the graphics segment its RSC7 page flags
    /// declare (what a loader can read before loading) and its stored texture chains. The port's own per-file
    /// figure ("… needs N MB of graphics memory, too much to load") is compared with this one to calibrate it.
    var graphicsFigure: Int { max(engineGraphicsBytes, textures.reduce(0) { $0 + $1.storedBytes }) }
}

/// The five figures, for a whole mod.
struct ModRuntimeEstimate: Codable {
    var runtime: BlackPortRuntime
    var files: [FileRuntimeCost] = []
    var archiveStorage: Int { files.reduce(0) { $0 + $1.archiveBytes } }
    var engineCounted: Int { files.reduce(0) { $0 + $1.engineSystemBytes + $1.engineGraphicsBytes } }
    var gpuTextures: Int { files.reduce(0) { $0 + $1.gpuBytes } }
    var storedTextures: Int { files.reduce(0) { $0 + $1.textures.reduce(0) { $0 + $1.storedBytes } } }
    /// Largest conversion buffers of the `concurrentLoads` biggest loads.
    var cpuDecodePeak: Int { files.map { $0.textures.map(\.transientBytes).max() ?? 0 }.sorted(by: >).prefix(max(1, runtime.concurrentLoads)).reduce(0, +) }
    var loadPeak: Int { files.map(\.loadTransientBytes).sorted(by: >).prefix(max(1, runtime.concurrentLoads)).reduce(0, +) }
    var resident: Int { files.reduce(0) { $0 + $1.residentBytes } }
    /// 5. Estimated peak while loading: everything resident plus the largest concurrent loads.
    var peak: Int { resident + loadPeak }
    var textureCount: Int { files.reduce(0) { $0 + $1.textures.count } }
    /// Files by their share of the peak, largest first.
    var responsible: [FileRuntimeCost] { files.filter { $0.peakBytes > 0 }.sorted { $0.peakBytes > $1.peakBytes } }
}

/// What a blood/gore asset does in GTA V's effect chain (names as GTA V uses them).
enum BloodRole: String, Codable, CaseIterable {
    case bodyWounds = "Body wounds (ped damage)"
    case splatterParticles = "Blood splatter / impact particles"
    case groundDecals = "Ground blood decals"
    case effectData = "Effect configuration (data)"

    static func classify(path: String, textureNames: [String] = []) -> BloodRole? {
        let p = path.lowercased(), name = (p as NSString).lastPathComponent, ext = (name as NSString).pathExtension
        let base = (name as NSString).deletingPathExtension
        if ModIntelligence.isBloodData(p) || ["bloodfx", "entityfx", "materialfx", "weaponfx", "decals", "peddamage", "vfx"].contains(where: base.hasPrefix) {
            return ModIntegrity.textExtensions.contains(ext) || ext == "ymt" ? .effectData : nil
        }
        if ext == "ypt" { return p.contains("blood") || p.contains("core") || p.contains("gore") || p.contains("impact") || textureNames.contains { $0.contains("blood") } ? .splatterParticles : nil }
        if ext == "ytd" || ext == "dds" {
            if base.contains("fxdecal") || base.contains("decal") { return .groundDecals }
            if base.contains("ped_damage") || base.contains("peddamage") || base.contains("wound") || base.contains("ped_blood") || p.contains("/peds/") && textureNames.contains { $0.contains("blood") || $0.contains("wound") } { return .bodyWounds }
            if textureNames.contains(where: { $0.contains("wound") || $0.contains("bullet_") }) { return .bodyWounds }
            if textureNames.contains(where: { $0.contains("blood") || $0.contains("splat") }) { return .groundDecals }
        }
        return nil
    }
}

enum BlackPortEstimator {
    static func estimate(_ p: ModFunctionalityProfile, runtime rt: BlackPortRuntime) -> ModRuntimeEstimate {
        var e = ModRuntimeEstimate(runtime: rt)
        for f in p.files.values.sorted(by: { $0.path < $1.path }) {
            let texs = (f.textures ?? []).map { t -> TextureRuntimeCost in
                var c = BlackPortMemoryModel.cost(name: t.name, format: t.format, width: t.width, height: t.height, mips: t.mips, rt: rt)
                c.transparency = t.stats.values.map(\.transparent).max() ?? 0
                return c
            }
            let sys = f.declaredSystem ?? 0, gfx = f.declaredGraphics ?? 0
            guard !texs.isEmpty || sys + gfx > 0 else { continue }
            let role = BloodRole.classify(path: f.path, textureNames: (f.textures ?? []).map { $0.name.lowercased() })
            let transient = Int(f.bytes) + sys + gfx + (texs.map(\.transientBytes).max() ?? 0)
            e.files.append(FileRuntimeCost(path: f.path, role: role, archiveBytes: Int(f.bytes), engineSystemBytes: sys, engineGraphicsBytes: gfx,
                                           gpuBytes: texs.reduce(0) { $0 + $1.gpuBytes }, loadTransientBytes: transient, textures: texs))
        }
        return e
    }
}

// MARK: Presets

enum BlackPortPreset: String, CaseIterable, Codable, Identifiable {
    case ultra = "Black Port Ultra", high = "Black Port High", balanced = "Black Port Balanced",
         aggressive = "Black Port Aggressive", extreme = "Black Port Extreme Low Memory", custom = "Custom Runtime Budget"
    var id: String { rawValue }
    /// Share of the game's texture headroom (limit − 1800 MB) the mod may take at its loading peak. These shares
    /// are YTD Studio's choice, not the port's: the port gives mods no budget of their own.
    var headroomShare: Double? {
        switch self { case .ultra: return 0.40; case .high: return 0.25; case .balanced: return 0.15; case .aggressive: return 0.08; case .extreme: return 0.04; case .custom: return nil }
    }
    func budgetBytes(_ rt: BlackPortRuntime, customMB: Int) -> Int {
        guard let s = headroomShare else { return max(1, customMB) << 20 }
        return max(16 << 20, Int(Double(rt.textureHeadroomMB << 20) * s))
    }
}

// MARK: Per-file limit learned from the port

/// The port refuses a whole file whose graphics memory is above a limit it does not publish ("x64/textures/fxdecal.ytd
/// needs 99 MB of graphics memory, too much to load"); every texture in a refused file is then missing, which is why
/// splatter and floor decals disappear while the rest of the mod works. The mod-wide preset budget can't prevent
/// that: one file can be under the mod's budget and still over the port's per-file limit.
///
/// What is known is only an upper bound: the refused figure. The target is half of the smallest refused figure
/// (in the port's measure) and halves again with each new refusal; the port's figure is converted to YTD Studio's
/// measure with the ratio between the two for the same file (calibration). No exact limit is assumed.
struct PortFileMemoryRule: Codable, Equatable {
    struct Refusal: Codable, Equatable {
        /// Lower-cased file name as the port named it.
        var file: String
        /// The port's figure, MB.
        var reportedMB: Double
        /// YTD Studio's figure (graphicsFigure) for the same file as it was loaded; nil when the file wasn't in the mod.
        var modelBytes: Int?
    }
    var refusals: [Refusal] = []
    /// Your own per-file limit in the port's measure (MB); nil = learn from refusals only.
    var userLimitMB: Int? = nil
    /// Share of the smallest refused figure the plan aims for.
    static let refusedShare = 0.5
    /// Smallest longest edge a texture in a file over the limit may be given (category floors give way to this:
    /// a smaller decal shows, a refused file shows nothing). A texture marked "keep" is still never reduced.
    static let minimumEdge = 64
    static let key = "blackport.fileRule"

    /// Port figure ÷ YTD Studio figure (median over the refusals that could be matched), clamped to 1/8…16.
    var ratio: Double? {
        let rs = refusals.compactMap { r -> Double? in
            guard let m = r.modelBytes, m > 0 else { return nil }
            return r.reportedMB * 1_048_576 / Double(m)
        }.sorted()
        guard !rs.isEmpty else { return nil }
        return min(16, max(0.125, rs[rs.count / 2]))
    }
    /// The per-file ceiling in the port's measure (MB).
    var portCeilingMB: Double? {
        let learned = refusals.map(\.reportedMB).min().map { $0 * Self.refusedShare }
        return [learned, userLimitMB.map(Double.init)].compactMap { $0 }.min()
    }
    /// The per-file limit in YTD Studio's measure (graphicsFigure); nil when nothing is known.
    var targetBytes: Int? { portCeilingMB.map { max(1 << 16, Int($0 * 1_048_576 / (ratio ?? 1))) } }
    var refusedNames: Set<String> { Set(refusals.map(\.file)) }

    /// Adds the files the log says the port refused for graphics memory. `loaded` is the estimate of the files the
    /// game actually loaded (the export when one was installed), used for the calibration. Returns the new refusals.
    @discardableResult
    mutating func record(_ log: PortLogAnalysis, loaded: ModRuntimeEstimate?) -> [Refusal] {
        var added: [Refusal] = []
        for f in log.findings where f.kind == .needsMemory {
            guard let mb = f.megabytes, mb > 0, let name = f.file?.lowercased() else { continue }
            let match = loaded?.files.filter { (($0.path.lowercased() as NSString).lastPathComponent) == name }.map(\.graphicsFigure).max()
            let r = Refusal(file: name, reportedMB: mb, modelBytes: match)
            if refusals.contains(where: { $0.file == r.file && abs($0.reportedMB - r.reportedMB) < 0.05 }) { continue }
            refusals.append(r); added.append(r)
        }
        return added
    }

    var summary: String {
        guard let ceiling = portCeilingMB, let t = targetBytes else { return "No per-file limit: the port hasn't refused a file yet (paste its message below), and none is set." }
        var s = String(format: "Per-file limit: %.1f MB in the port's measure", ceiling)
        if let r = ratio { s += String(format: " = %@ in YTD Studio's measure (port figure ÷ YTD Studio figure = %.2f, from %d refusal(s))", GraphicsBudget.mb(t), r, refusals.count) }
        else { s += " (no calibration: the refused file wasn't in this mod, so the two measures are taken as equal)" }
        if let m = refusals.map(\.reportedMB).min() { s += String(format: ". The port refused %.1f MB, so its limit is lower; the target is half of that and halves again if it is refused again", m) }
        return s + "."
    }

    static func current(_ d: UserDefaults = .standard) -> PortFileMemoryRule {
        d.data(forKey: key).flatMap { try? JSONDecoder().decode(PortFileMemoryRule.self, from: $0) } ?? PortFileMemoryRule()
    }
    func save(_ d: UserDefaults = .standard) { if let data = try? JSONEncoder().encode(self) { d.set(data, forKey: Self.key) } }
}

// MARK: Budget planning

/// What a texture is for, so each kind gets its own floor and reduction priority.
enum TextureCategory: String, CaseIterable, Codable {
    case bloodDecals = "Blood decals", bloodTextures = "Blood & wound textures", particles = "Particle effects",
         groundEffects = "Ground & surface effects", alphaHeavy = "Alpha-heavy textures", other = "Other mod textures"
    /// Reduced in this order: other textures first, blood decals last.
    var tier: Int { [TextureCategory.other, .alphaHeavy, .groundEffects, .particles, .bloodTextures, .bloodDecals].firstIndex(of: self)! }
    static func classify(role: BloodRole?, name: String, transparency: Double) -> TextureCategory {
        let t = name.lowercased()
        if role == .groundDecals || t.contains("decal") || t.contains("splat") { return .bloodDecals }
        if role == .bodyWounds || t.contains("blood") || t.contains("wound") || t.contains("gore") { return .bloodTextures }
        if role == .splatterParticles { return .particles }
        if ["ground", "puddle", "pool", "surface", "impact", "bullet_hole"].contains(where: t.contains) { return .groundEffects }
        if transparency > 0.3 { return .alphaHeavy }
        return .other
    }
}

/// The user's per-category limits and the planning margin (Black Port screen). Floors are the smallest longest
/// edge a texture of that kind may be given; 0 means "never reduce".
struct BlackPortProtection: Codable, Equatable {
    var bloodDecals = 256, bloodTextures = 256, particles = 128, groundEffects = 256, alphaHeavy = 128, other = 64
    /// The plan aims this far below the budget (estimates have error); the result is still judged against the budget.
    var safetyMarginPercent = 10.0
    static let key = "blackport.protection"
    func floor(_ c: TextureCategory) -> Int {
        let v: Int
        switch c { case .bloodDecals: v = bloodDecals; case .bloodTextures: v = bloodTextures; case .particles: v = particles
                   case .groundEffects: v = groundEffects; case .alphaHeavy: v = alphaHeavy; case .other: v = other }
        return v <= 0 ? Int.max : v
    }
    static func current(_ d: UserDefaults = .standard) -> BlackPortProtection {
        d.data(forKey: key).flatMap { try? JSONDecoder().decode(BlackPortProtection.self, from: $0) } ?? BlackPortProtection()
    }
    func save(_ d: UserDefaults = .standard) { if let data = try? JSONEncoder().encode(self) { d.set(data, forKey: Self.key) } }
}

struct BudgetPlanStep: Codable, Equatable { let path: String; let texture: String; let fromEdge: Int; let toEdge: Int; let savedBytes: Int }

enum BlackPortPlanner {
    /// Smallest longest edge per role. Decal and wound edges keep their shape and alpha detail; particle sheets
    /// keep enough cells; others can go lower. Mip chains are never removed (reduction drops top levels only).
    static func floorEdge(role: BloodRole?, texture: String, transparency: Double = 0, protection: BlackPortProtection = BlackPortProtection()) -> Int {
        protection.floor(TextureCategory.classify(role: role, name: texture, transparency: transparency))
    }

    /// Caps (path → texture → longest edge) that bring the estimated peak within `budget`, halving the texture with the
    /// largest GPU cost first. Blood and decal textures are only reduced when nothing else can be, and never below
    /// their floor. `existing` caps are kept (iterations only tighten). Returns the caps, the steps and the
    /// estimated peak after them.
    static func plan(_ e: ModRuntimeEstimate, budget: Int, existing: [String: [String: Int]] = [:], protectBlood: Bool = true,
                     protection: BlackPortProtection = BlackPortProtection(), fileLimit: Int? = nil)
        -> (caps: [String: [String: Int]], steps: [BudgetPlanStep], peak: Int, overFileLimit: [String]) {
        struct Item { let file: Int; let tex: Int; var edge: Int; let floor: Int; let tier: Int; let keep: Bool }
        var caps = existing
        var items: [Item] = []
        for (fi, f) in e.files.enumerated() {
            for (ti, t) in f.textures.enumerated() {
                let longest = max(t.width, t.height)
                let edge = min(longest, caps[f.path]?[t.name.lowercased()].flatMap { $0 > 0 ? $0 : nil } ?? longest)
                // A cap of 0 is the user's "keep this texture": the planner never reduces it.
                let cat = TextureCategory.classify(role: f.role, name: t.name, transparency: t.transparency)
                let floor = caps[f.path]?[t.name.lowercased()] == 0 ? Int.max : protection.floor(cat)
                items.append(Item(file: fi, tex: ti, edge: edge, floor: floor, tier: protectBlood ? cat.tier : 0, keep: caps[f.path]?[t.name.lowercased()] == 0))
            }
        }
        func cost(_ i: Item) -> TextureRuntimeCost {
            let t = e.files[i.file].textures[i.tex]
            var w = t.width, h = t.height, m = t.mips
            while max(w, h) > i.edge, m > 1 { w = max(1, w / 2); h = max(1, h / 2); m -= 1 }          // top levels dropped
            while max(w, h) > i.edge, t.mips == 1, min(w, h) >= 8 { w /= 2; h /= 2 }                  // single level resampled
            return BlackPortMemoryModel.cost(name: t.name, format: t.format, width: w, height: h, mips: m, rt: e.runtime)
        }
        var costs = items.map(cost)
        var byFile = [[Int]](repeating: [], count: e.files.count)
        for (k, it) in items.enumerated() { byFile[it.file].append(k) }
        func peak() -> Int {
            var resident = 0, loads: [Int] = []
            for (fi, f) in e.files.enumerated() {
                let cs = byFile[fi].map { costs[$0] }
                let orig = f.textures.reduce(0) { $0 + $1.storedBytes }, now = cs.reduce(0) { $0 + $1.storedBytes }
                let gfx = max(0, f.engineGraphicsBytes - (orig - now))          // texture data leaves the graphics segment
                let arch = max(0, f.archiveBytes - (orig - now))                 // and (at most) the stored file
                resident += f.engineSystemBytes + gfx + cs.reduce(0) { $0 + $1.gpuBytes }
                loads.append(arch + f.engineSystemBytes + gfx + (cs.map(\.transientBytes).max() ?? 0))
            }
            return resident + loads.sorted(by: >).prefix(max(1, e.runtime.concurrentLoads)).reduce(0, +)
        }
        /// The file's graphics figure after the caps (as FileRuntimeCost.graphicsFigure).
        func figure(_ fi: Int) -> Int {
            let f = e.files[fi], cs = byFile[fi].map { costs[$0] }
            let orig = f.textures.reduce(0) { $0 + $1.storedBytes }, now = cs.reduce(0) { $0 + $1.storedBytes }
            return max(max(0, f.engineGraphicsBytes - (orig - now)), now)
        }
        var steps: [BudgetPlanStep] = []
        func halve(_ pick: Int) {
            let before = costs[pick].gpuBytes, from = items[pick].edge
            items[pick].edge = from / 2
            costs[pick] = cost(items[pick])
            let f = e.files[items[pick].file], t = f.textures[items[pick].tex]
            caps[f.path, default: [:]][t.name.lowercased()] = items[pick].edge
            steps.append(BudgetPlanStep(path: f.path, texture: t.name, fromEdge: from, toEdge: items[pick].edge, savedBytes: before - costs[pick].gpuBytes))
        }
        // Per-file limit first (a file over it is refused whole by the port): within each such file, lowest tier and
        // largest texture first, the category floors first, then down to PortFileMemoryRule.minimumEdge.
        var overFileLimit: [String] = []
        if let limit = fileLimit {
            for fi in e.files.indices where figure(fi) > limit {
                for relaxed in [false, true] {
                    while figure(fi) > limit {
                        let open = byFile[fi].filter { i in
                            let it = items[i], t = e.files[it.file].textures[it.tex]
                            let floor = relaxed ? min(it.floor, Self.relaxedFloor) : it.floor
                            return !it.keep && floor != Int.max && it.edge / 2 >= floor && (t.mips > 1 || it.edge / 2 >= 8)
                        }
                        guard let tier = open.map({ items[$0].tier }).min(),
                              let pick = open.filter({ items[$0].tier == tier }).max(by: { costs[$0].storedBytes < costs[$1].storedBytes }) else { break }
                        halve(pick)
                    }
                }
                if figure(fi) > limit { overFileLimit.append(e.files[fi].path) }
            }
        }
        var current = peak()
        while current > budget {
            // Lowest tier first (other textures before alpha-heavy, ground, particles, blood, decals).
            let open = items.indices.filter { i in
                let it = items[i], t = e.files[it.file].textures[it.tex]
                return it.floor != Int.max && it.edge / 2 >= it.floor && (t.mips > 1 || it.edge / 2 >= 8)
            }
            guard let tier = open.map({ items[$0].tier }).min() else { break }
            let pool = open.filter { items[$0].tier == tier }
            guard let pick = pool.max(by: { costs[$0].gpuBytes < costs[$1].gpuBytes }) else { break }
            halve(pick)
            current = peak()
        }
        return (caps, steps, current, overFileLimit)
    }
    /// Floor used for a file over the per-file limit once the category floors are exhausted.
    static var relaxedFloor: Int { PortFileMemoryRule.minimumEdge }
}

// MARK: Optimising for the runtime

struct BlackPortResult {
    var preset: BlackPortPreset
    var budget: Int
    var before: ModRuntimeEstimate
    var after: ModRuntimeEstimate?
    var port: IOSPortCompatibility.ReadyResult?
    var caps: [String: [String: Int]] = [:]
    var steps: [BudgetPlanStep] = []
    var passes = 0
    var log: [String] = []
    /// The plan's target: the budget minus the safety margin.
    var planningTarget = 0
    /// Re-read export checks per texture (format, mips, alpha, size) and per file (runtime reduction).
    var validation: BlackPortValidation?
    var outputURL: URL? { port?.outputURL }
    var withinSafetyMargin: Bool { (after?.peak ?? Int.max) <= planningTarget }
    var withinBudget: Bool { (after?.peak ?? Int.max) <= budget }
    /// Structural: the export re-opened, passed ModIntegrity verification and the port check.
    var structurallyValid: Bool { port?.optimize?.integrity?.passed != false && port?.ready == true }
    /// Files still responsible for going over, largest first.
    var overBudgetResponsible: [FileRuntimeCost] { withinBudget ? [] : (after?.responsible ?? []) }
    /// The per-file limit used (YTD Studio's measure), from PortFileMemoryRule; nil when none is known.
    var fileLimit: Int?
    /// Files of the export still above the per-file limit (the port would refuse them, by the learned limit).
    var overFileLimit: [FileRuntimeCost] {
        guard let l = fileLimit else { return [] }
        return (after ?? before).files.filter { $0.graphicsFigure > l }.sorted { $0.graphicsFigure > $1.graphicsFigure }
    }
    var withinFileLimit: Bool { overFileLimit.isEmpty }
    /// Before → after for every texture of the mod (dimensions, format, mips, GPU estimate, transparency, method).
    var textureChanges: [BlackPortTextureChange] { after.map { BlackPortTextureChange.compare(before: before, after: $0) } ?? [] }
}

/// One texture before and after, read back from the export (not from the plan).
struct BlackPortTextureChange: Codable, Identifiable {
    var id: String { path + "/" + name }
    let path: String, name: String
    let formatBefore: String, formatAfter: String
    let widthBefore: Int, heightBefore: Int, mipsBefore: Int
    let widthAfter: Int, heightAfter: Int, mipsAfter: Int
    let gpuBefore: Int, gpuAfter: Int
    let storedBefore: Int, storedAfter: Int
    let transparencyBefore: Double, transparencyAfter: Double
    /// How it was rebuilt, from what the export shows: unchanged, top mip levels dropped (no re-encoding), or
    /// resampled and re-encoded (a single-level texture, or a new chain).
    let method: String
    var changed: Bool { widthAfter != widthBefore || heightAfter != heightBefore || mipsAfter != mipsBefore || formatAfter != formatBefore }
    var line: String {
        String(format: "%@ %@: %d×%d %@ %d mip(s) → %d×%d %@ %d mip(s) • GPU %@ → %@ • alpha %d%% → %d%% • %@",
               (path as NSString).lastPathComponent, name, widthBefore, heightBefore, formatBefore, mipsBefore, widthAfter, heightAfter, formatAfter, mipsAfter,
               GraphicsBudget.mb(gpuBefore), GraphicsBudget.mb(gpuAfter), Int((transparencyBefore * 100).rounded()), Int((transparencyAfter * 100).rounded()), method)
    }

    static func compare(before: ModRuntimeEstimate, after: ModRuntimeEstimate) -> [BlackPortTextureChange] {
        var out: [BlackPortTextureChange] = []
        for b in before.files {
            let lb = b.path.lowercased()
            guard let a = after.files.first(where: { $0.path.lowercased() == lb })
                    ?? after.files.first(where: { $0.path.lowercased().hasSuffix(lb) || lb.hasSuffix($0.path.lowercased()) }) else { continue }
            let byName = Dictionary(a.textures.map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { x, _ in x })
            for t in b.textures {
                guard let n = byName[t.name.lowercased()] else { continue }
                let method: String
                if n.width == t.width && n.height == t.height && n.mips == t.mips && n.format == t.format { method = "unchanged" }
                else if n.width == t.width && n.height == t.height { method = n.format != t.format ? "format changed (opaque DXT5 → DXT1, lossless)" : "mip chain changed" }
                else if t.mips > 1, n.mips < t.mips, n.mips >= 1, max(1, t.width >> (t.mips - n.mips)) == n.width, max(1, t.height >> (t.mips - n.mips)) == n.height {
                    method = "top \(t.mips - n.mips) mip level(s) dropped (kept levels not re-encoded)"
                } else { method = "resampled and re-encoded" + (n.mips > 1 && t.mips == 1 ? ", \(n.mips) mip levels generated" : "") }
                out.append(BlackPortTextureChange(path: b.path, name: t.name, formatBefore: TextureFormatInfo.name(t.format), formatAfter: TextureFormatInfo.name(n.format),
                                                  widthBefore: t.width, heightBefore: t.height, mipsBefore: t.mips, widthAfter: n.width, heightAfter: n.height, mipsAfter: n.mips,
                                                  gpuBefore: t.gpuBytes, gpuAfter: n.gpuBytes, storedBefore: t.storedBytes, storedAfter: n.storedBytes,
                                                  transparencyBefore: t.transparency, transparencyAfter: n.transparency, method: method))
            }
        }
        return out
    }
}

enum BlackPortOptimizer {
    /// Options with no limit of their own: only the budget plan (and lossless steps) change textures.
    static func budgetOptions(_ base: UniversalModEngine.Options) -> UniversalModEngine.Options {
        var o = base
        o.policy.maxEdge = 16384; o.policy.scaleSteps = 0; o.policy.scalePercent = 100
        o.policy.normalMaxEdge = nil; o.policy.specularMaxEdge = nil; o.policy.diffuseMaxEdge = nil; o.policy.decalMaxEdge = nil
        o.policy.resample = true
        o.budget.perFileBytes = nil; o.budget.categoryMaxEdge = [:]; o.budget.useLowerResolutionAlternatives = false
        return o
    }

    /// Optimises `input` for the runtime and budget: plans per-texture caps from the measured profile, exports through
    /// the iOS port path (verification, 16 MB limit, header fixes), measures the export again and tightens up to
    /// 3 times. `extraCaps` (e.g. from a game log) are kept. The original is never changed.
    static func optimize(_ input: URL, outputDirectory: URL, runtime: BlackPortRuntime, preset: BlackPortPreset, customMB: Int = 256,
                         base: UniversalModEngine.Options, extraCaps: [String: [String: Int]] = [:],
                         protection: BlackPortProtection = BlackPortProtection(), fileRule: PortFileMemoryRule = PortFileMemoryRule(),
                         cancel: CancelFlag = CancelFlag(), progress: @escaping UniversalModEngine.Progress = { _ in }) throws -> BlackPortResult {
        let budget = preset.budgetBytes(runtime, customMB: customMB)
        let fileLimit = fileRule.targetBytes
        let target = Int(Double(budget) * max(0, min(0.9, 1 - protection.safetyMarginPercent / 100)))
        var opts = budgetOptions(base)
        progress("Measuring the mod for the runtime")
        let original = try ModIntegrity.profile(input, options: opts, cancel: cancel)
        let before = BlackPortEstimator.estimate(original, runtime: runtime)
        var result = BlackPortResult(preset: preset, budget: budget, before: before)
        result.planningTarget = target
        result.fileLimit = fileLimit
        if let fileLimit { result.log.append("Per-file limit \(GraphicsBudget.mb(fileLimit)) (learned from the port's refusals; see the Black Port screen). Files above it lose textures in tier order, down to \(PortFileMemoryRule.minimumEdge) px if their category floor isn't enough.") }
        var exportedProfile: ModFunctionalityProfile?
        var caps = extraCaps
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let single = !(fm.fileExists(atPath: input.path, isDirectory: &isDir) && isDir.boolValue) && !["zip", "oiv"].contains(input.pathExtension.lowercased())
        var current = before
        for pass in 0..<3 {
            if cancel.isSet { throw ZipError.cancelled }
            let p = BlackPortPlanner.plan(current, budget: target, existing: caps, protection: protection, fileLimit: fileLimit)
            caps.merge(p.caps) { old, new in old.merging(new) { min($0, $1) } }
            result.steps += p.steps
            opts.textureOverrides = caps
            let dir = outputDirectory.appendingPathComponent(".blackport-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            progress("Optimising for \(preset.rawValue) (pass \(pass + 1))")
            let r = try IOSPortCompatibility.makeReady(input, outputDirectory: dir, options: opts, cancel: cancel, progress: progress)
            result.passes = pass + 1
            if let old = result.port?.outputURL { try? fm.removeItem(at: old.deletingLastPathComponent()) }
            result.port = r
            guard let out = r.outputURL else { try? fm.removeItem(at: dir); result.after = before; break }
            let exported = try ModIntegrity.profile(out, options: opts, cancel: cancel, singleFileName: single ? input.lastPathComponent : nil)
            current = BlackPortEstimator.estimate(exported, runtime: runtime)
            exportedProfile = exported
            result.after = current
            result.log.append("Pass \(pass + 1): estimated peak \(GraphicsBudget.mb(current.peak)) (budget \(GraphicsBudget.mb(budget))), GPU textures \(GraphicsBudget.mb(current.gpuTextures)).")
            let filesOver = fileLimit.map { l in current.files.filter { $0.graphicsFigure > l } } ?? []
            if !filesOver.isEmpty { result.log.append("Pass \(pass + 1): over the per-file limit: " + filesOver.map { "\($0.path) \(GraphicsBudget.mb($0.graphicsFigure))" }.joined(separator: ", ")) }
            if (current.peak <= target && filesOver.isEmpty) || p.steps.isEmpty { break }
        }
        result.caps = caps
        // Move the final export next to the other exports.
        if let out = result.port?.outputURL {
            let final = StudioFiles.uniqueURL(in: outputDirectory, name: out.lastPathComponent)
            try fm.moveItem(at: out, to: final)
            try? fm.removeItem(at: out.deletingLastPathComponent())
            result.port?.outputURL = final
        }
        if let ex = exportedProfile, let after = result.after {
            let v = BlackPortValidation.check(original: original, exported: ex, before: before, after: after, planned: Set(result.steps.map(\.path)))
            result.validation = v
            result.log += v.issues.map { "❌ " + $0 } + v.noRuntimeReduction.map { "⚠️ " + $0 }
        }
        if result.withinBudget && !result.withinSafetyMargin {
            result.log.append("Within the budget but inside the \(Int(protection.safetyMarginPercent)) % safety margin: estimates can be off; test in the game.")
        }
        if fileLimit != nil {
            let over = result.overFileLimit
            result.log.append(over.isEmpty ? "Every file is within the per-file limit (estimate in YTD Studio's measure; the port's own check decides)."
                              : "Still over the per-file limit: " + over.map { "\($0.path) \(GraphicsBudget.mb($0.graphicsFigure))" }.joined(separator: ", ")
                                + ". Textures marked keep, or already at \(PortFileMemoryRule.minimumEdge) px, were not reduced further.")
        }
        if !result.withinBudget {
            result.log.append("Still over the budget. Responsible: " + (result.after ?? before).responsible.prefix(5).map { "\($0.path) \(GraphicsBudget.mb($0.peakBytes))" }.joined(separator: ", ")
                              + ". Blood and decal textures were not reduced below their floor (256 px); choose a larger budget or a stronger preset.")
        }
        return result
    }
}


// MARK: Runtime validation of the export

/// Compares the re-read export with the original, per texture and per file. It reports facts only: a smaller
/// archive with unchanged GPU memory is reported as NOT reducing the runtime allocation.
struct BlackPortValidation: Codable {
    var texturesChecked = 0
    var issues: [String] = []
    var noRuntimeReduction: [String] = []
    var passed: Bool { issues.isEmpty }

    /// `planned`: files the plan reduced (only those, and files that got smaller, are checked for a runtime reduction).
    static func check(original: ModFunctionalityProfile, exported: ModFunctionalityProfile, before: ModRuntimeEstimate, after: ModRuntimeEstimate,
                      planned: Set<String> = []) -> BlackPortValidation {
        var v = BlackPortValidation()
        func find(_ p: String) -> FileRequirement? { exported.files[p] ?? exported.files.first { $0.key.lowercased().hasSuffix(p.lowercased()) }?.value }
        for f in original.files.values.sorted(by: { $0.path < $1.path }) {
            guard let g = find(f.path) else { if f.textures?.isEmpty == false { v.issues.append("\(f.path): missing from the export") }; continue }
            if let e = g.openError { v.issues.append("\(f.path): the exported file doesn't open (\(e))"); continue }
            let newTex = Dictionary((g.textures ?? []).map { ($0.name.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
            for o in f.textures ?? [] {
                v.texturesChecked += 1
                guard let n = newTex[o.name.lowercased()] else { v.issues.append("\(f.path)/\(o.name): texture lost"); continue }
                let oAlpha = o.stats.values.map(\.transparent).max() ?? 0, nAlpha = n.stats.values.map(\.transparent).max() ?? 0
                if n.format != o.format {
                    // The only format change YTD Studio makes is opaque DXT5 → DXT1 (lossless for opaque texels).
                    let allowed = o.format == BlackPortMemoryModel.dxt5 && n.format == BlackPortMemoryModel.dxt1 && oAlpha <= 0.0001
                    if !allowed { v.issues.append("\(f.path)/\(o.name): format changed \(TextureFormatInfo.name(o.format)) → \(TextureFormatInfo.name(n.format))") }
                }
                if n.width > o.width || n.height > o.height { v.issues.append("\(f.path)/\(o.name): larger than the original") }
                let maxMips = Int(log2(Double(max(1, max(n.width, n.height))))) + 1
                if n.mips < 1 || n.mips > maxMips || (o.mips > 1 && n.mips == 1 && max(n.width, n.height) > 4) {
                    v.issues.append("\(f.path)/\(o.name): mip chain \(n.mips) level(s) for \(n.width)×\(n.height) (original \(o.mips))")
                }
                if oAlpha > 0.01 && nAlpha <= 0.005 { v.issues.append("\(f.path)/\(o.name): transparency lost") }
            }
        }
        let b = Dictionary(before.files.map { ($0.path.lowercased(), $0) }, uniquingKeysWith: { a, _ in a })
        for a in after.files {
            guard let o = b[a.path.lowercased()] ?? b.first(where: { a.path.lowercased().hasSuffix($0.key) || $0.key.hasSuffix(a.path.lowercased()) })?.value else { continue }
            let wasPlanned = planned.contains(o.path) || planned.contains { a.path.lowercased().hasSuffix($0.lowercased()) }
            if a.gpuBytes >= o.gpuBytes && o.gpuBytes > 0 && (wasPlanned || a.archiveBytes < o.archiveBytes) {
                v.noRuntimeReduction.append(a.archiveBytes < o.archiveBytes
                    ? "\(a.path): the file is smaller (\(GraphicsBudget.mb(o.archiveBytes)) → \(GraphicsBudget.mb(a.archiveBytes))) but its estimated GPU memory is unchanged (\(GraphicsBudget.mb(a.gpuBytes)))."
                    : "\(a.path): estimated GPU memory not reduced (\(GraphicsBudget.mb(a.gpuBytes))).")
            }
        }
        return v
    }
}
