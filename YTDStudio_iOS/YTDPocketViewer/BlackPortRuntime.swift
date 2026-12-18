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
            let texs = (f.textures ?? []).map { BlackPortMemoryModel.cost(name: $0.name, format: $0.format, width: $0.width, height: $0.height, mips: $0.mips, rt: rt) }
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

// MARK: Budget planning

struct BudgetPlanStep: Codable, Equatable { let path: String; let texture: String; let fromEdge: Int; let toEdge: Int; let savedBytes: Int }

enum BlackPortPlanner {
    /// Smallest longest edge per role. Decal and wound edges keep their shape and alpha detail; particle sheets
    /// keep enough cells; others can go lower. Mip chains are never removed (reduction drops top levels only).
    static func floorEdge(role: BloodRole?, texture: String) -> Int {
        let t = texture.lowercased()
        if role == .groundDecals || role == .bodyWounds || t.contains("decal") || t.contains("blood") || t.contains("wound") || t.contains("splat") { return 256 }
        if role == .splatterParticles { return 128 }
        return 64
    }

    /// Caps (path → texture → longest edge) that bring the estimated peak within `budget`, halving the texture with the
    /// largest GPU cost first. Blood and decal textures are only reduced when nothing else can be, and never below
    /// their floor. `existing` caps are kept (iterations only tighten). Returns the caps, the steps and the
    /// estimated peak after them.
    static func plan(_ e: ModRuntimeEstimate, budget: Int, existing: [String: [String: Int]] = [:], protectBlood: Bool = true)
        -> (caps: [String: [String: Int]], steps: [BudgetPlanStep], peak: Int) {
        struct Item { let file: Int; let tex: Int; var edge: Int; let floor: Int; let blood: Bool }
        var caps = existing
        var items: [Item] = []
        for (fi, f) in e.files.enumerated() {
            for (ti, t) in f.textures.enumerated() {
                let longest = max(t.width, t.height)
                let edge = min(longest, caps[f.path]?[t.name.lowercased()].flatMap { $0 > 0 ? $0 : nil } ?? longest)
                // A cap of 0 is the user's "keep this texture": the planner never reduces it.
                let floor = caps[f.path]?[t.name.lowercased()] == 0 ? Int.max : floorEdge(role: f.role, texture: t.name)
                let blood = f.role != nil || floorEdge(role: nil, texture: t.name) > 64
                items.append(Item(file: fi, tex: ti, edge: edge, floor: floor, blood: blood))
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
        var steps: [BudgetPlanStep] = []
        var current = peak()
        while current > budget {
            func candidates(_ allowBlood: Bool) -> [Int] {
                items.indices.filter { i in
                    let it = items[i], t = e.files[it.file].textures[it.tex]
                    return it.edge / 2 >= it.floor && (allowBlood || !it.blood || !protectBlood) && (t.mips > 1 || it.edge / 2 >= 8)
                }
            }
            var pool = candidates(false)
            if pool.isEmpty { pool = candidates(true) }
            guard let pick = pool.max(by: { costs[$0].gpuBytes < costs[$1].gpuBytes }) else { break }
            let before = costs[pick].gpuBytes, from = items[pick].edge
            items[pick].edge = from / 2
            costs[pick] = cost(items[pick])
            let f = e.files[items[pick].file], t = f.textures[items[pick].tex]
            caps[f.path, default: [:]][t.name.lowercased()] = items[pick].edge
            steps.append(BudgetPlanStep(path: f.path, texture: t.name, fromEdge: from, toEdge: items[pick].edge, savedBytes: before - costs[pick].gpuBytes))
            current = peak()
        }
        return (caps, steps, current)
    }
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
    var outputURL: URL? { port?.outputURL }
    var withinBudget: Bool { (after?.peak ?? Int.max) <= budget }
    /// Structural: the export re-opened, passed ModIntegrity verification and the port check.
    var structurallyValid: Bool { port?.optimize?.integrity?.passed != false && port?.ready == true }
    /// Files still responsible for going over, largest first.
    var overBudgetResponsible: [FileRuntimeCost] { withinBudget ? [] : (after?.responsible ?? []) }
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
                         cancel: CancelFlag = CancelFlag(), progress: @escaping UniversalModEngine.Progress = { _ in }) throws -> BlackPortResult {
        let budget = preset.budgetBytes(runtime, customMB: customMB)
        var opts = budgetOptions(base)
        progress("Measuring the mod for the runtime")
        let original = try ModIntegrity.profile(input, options: opts, cancel: cancel)
        let before = BlackPortEstimator.estimate(original, runtime: runtime)
        var result = BlackPortResult(preset: preset, budget: budget, before: before)
        var caps = extraCaps
        let fm = FileManager.default
        var isDir: ObjCBool = false
        let single = !(fm.fileExists(atPath: input.path, isDirectory: &isDir) && isDir.boolValue) && !["zip", "oiv"].contains(input.pathExtension.lowercased())
        var current = before
        for pass in 0..<3 {
            if cancel.isSet { throw ZipError.cancelled }
            let p = BlackPortPlanner.plan(current, budget: budget, existing: caps)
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
            result.after = current
            result.log.append("Pass \(pass + 1): estimated peak \(GraphicsBudget.mb(current.peak)) (budget \(GraphicsBudget.mb(budget))), GPU textures \(GraphicsBudget.mb(current.gpuTextures)).")
            if current.peak <= budget || p.steps.isEmpty { break }
        }
        result.caps = caps
        // Move the final export next to the other exports.
        if let out = result.port?.outputURL {
            let final = StudioFiles.uniqueURL(in: outputDirectory, name: out.lastPathComponent)
            try fm.moveItem(at: out, to: final)
            try? fm.removeItem(at: out.deletingLastPathComponent())
            result.port?.outputURL = final
        }
        if !result.withinBudget {
            result.log.append("Still over the budget. Responsible: " + (result.after ?? before).responsible.prefix(5).map { "\($0.path) \(GraphicsBudget.mb($0.peakBytes))" }.joined(separator: ", ")
                              + ". Blood and decal textures were not reduced below their floor (256 px); choose a larger budget or a stronger preset.")
        }
        return result
    }
}
