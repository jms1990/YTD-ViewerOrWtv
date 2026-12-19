import Foundation
#if os(iOS)
import os
#endif
#if canImport(Metal)
import Metal
#endif
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - The device this app runs on, and the presets that follow from it
//
// Everything is READ from the system at run time: the model identifier (uname / simulator environment), physical
// RAM (ProcessInfo), memory this process may still allocate (os_proc_available_memory, iOS), free storage, the GPU
// (Metal) and whether it samples BC/DXT textures natively. The identifier → marketing-name table only labels the
// device; no setting depends on the name, so an unknown or future model gets correct presets from its measured
// figures. Graphics-memory figures produced here are BUDGETS FOR TEXTURE DICTIONARIES, derived from RAM by a
// stated rule; they are not measurements of what GTA V can allocate (the game does not publish that).

struct DeviceProfile: Codable, Equatable {
    var identifier: String
    var marketingName: String?
    var family: String
    var physicalMemory: UInt64
    /// Memory this process could still allocate right now (iOS only; nil where the API is unavailable).
    var availableProcessMemory: UInt64?
    var availableStorage: Int64?
    var processorCount: Int
    var systemVersion: String
    var lowPowerMode: Bool
    var thermalState: String
    var gpuName: String?
    var gpuFamily: String?
    /// The GPU samples BC1–BC7 (DXT) textures natively. When false, a port must convert GTA V's DXT textures,
    /// which costs memory and time; nil = unknown.
    var supportsBC: Bool?
    var screen: String? = nil

    var displayName: String { marketingName ?? "\(family) (\(identifier))" }
    var ramGB: Double { Double(physicalMemory) / 1_073_741_824 }

    static func machineIdentifier(environment: [String: String] = ProcessInfo.processInfo.environment) -> String {
        if let sim = environment["SIMULATOR_MODEL_IDENTIFIER"], !sim.isEmpty { return sim }
        var u = utsname()
        uname(&u)
        return withUnsafeBytes(of: &u.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    static func family(_ id: String) -> String {
        for (prefix, name) in [("iPhone", "iPhone"), ("iPad", "iPad"), ("iPod", "iPod touch"), ("Mac", "Mac"), ("arm64", "Simulator"), ("x86_64", "Simulator")] where id.hasPrefix(prefix) { return name }
        return "Unknown device"
    }

    /// Model identifiers → names (labels only). Unknown identifiers are shown as they are.
    static let names: [String: String] = [
        "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max", "iPhone12,8": "iPhone SE (2nd generation)",
        "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12", "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
        "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max", "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13",
        "iPhone14,6": "iPhone SE (3rd generation)", "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
        "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max", "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
        "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
        "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max", "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus", "iPhone17,5": "iPhone 16e",
        "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max", "iPhone18,3": "iPhone 17", "iPhone18,4": "iPhone Air"
    ]

    static func current() -> DeviceProfile {
        let id = machineIdentifier()
        let info = ProcessInfo.processInfo
        var p = DeviceProfile(identifier: id, marketingName: names[id], family: family(id), physicalMemory: info.physicalMemory,
                              availableProcessMemory: nil, availableStorage: StudioStorage.availableBytes(at: FileManager.default.temporaryDirectory),
                              processorCount: info.activeProcessorCount, systemVersion: info.operatingSystemVersionString,
                              lowPowerMode: false, thermalState: "nominal", gpuName: nil, gpuFamily: nil, supportsBC: nil)
        #if os(iOS)
        let avail = os_proc_available_memory()
        if avail > 0 { p.availableProcessMemory = UInt64(avail) }
        p.lowPowerMode = info.isLowPowerModeEnabled
        #endif
        #if canImport(Darwin)
        switch info.thermalState {
        case .nominal: p.thermalState = "nominal"
        case .fair: p.thermalState = "fair"
        case .serious: p.thermalState = "serious"
        case .critical: p.thermalState = "critical"
        @unknown default: p.thermalState = "unknown"
        }
        #endif
        #if canImport(Metal)
        if let gpu = MTLCreateSystemDefaultDevice() {
            p.gpuName = gpu.name
            let families: [(MTLGPUFamily, String)] = [(.apple9, "Apple 9"), (.apple8, "Apple 8"), (.apple7, "Apple 7"), (.apple6, "Apple 6"), (.apple5, "Apple 5"), (.apple4, "Apple 4")]
            p.gpuFamily = families.first { gpu.supportsFamily($0.0) }?.1
            if #available(iOS 16.4, macOS 11.0, *) { p.supportsBC = gpu.supportsBCTextureCompression }
        }
        #endif
        return p
    }

    // MARK: Presets

    /// The texture-dictionary budget the presets scale from: 1/48 of RAM, clamped to 32–256 MB (the same rule as
    /// Settings ▸ Processing ▸ Automatic). When this process has less memory left than RAM suggests, the smaller
    /// figure wins: iOS, background apps and the game's own allocations all share the same memory.
    var baseBudgetBytes: Int {
        var ram = Double(physicalMemory)
        if let a = availableProcessMemory, a > 0 { ram = min(ram, Double(a) * 2) }
        return Int(min(256.0, max(32.0, ram / 48 / 1_048_576)) * 1_048_576)
    }

    func presets() -> [DevicePreset] { DevicePreset.Kind.allCases.filter { $0 != .custom }.map { DevicePreset(kind: $0, device: self) } }

    /// The preset this device starts with: Balanced, or Performance/Low memory on small-RAM devices, under low-power
    /// mode or when the device is already hot.
    var recommended: DevicePreset.Kind {
        if ramGB < 3.5 { return .lowMemory }
        if lowPowerMode || thermalState == "serious" || thermalState == "critical" || ramGB < 5.5 { return .performance }
        return .balanced
    }
}

struct DevicePreset: Identifiable, Equatable {
    enum Kind: String, CaseIterable, Identifiable {
        case ultra = "Ultra quality", high = "High quality", balanced = "Balanced", performance = "Performance",
             lowMemory = "Low memory", extreme = "Extreme memory saver", custom = "Custom"
        var id: String { rawValue }
    }
    let kind: Kind
    let maxEdge: Int
    let decalEdge: Int?
    let budgetBytes: Int?
    let keepNormalAndSpecular: Bool
    let scalePercent: Double
    var id: String { kind.rawValue }

    init(kind: Kind, device: DeviceProfile) {
        self.kind = kind
        let b = device.baseBudgetBytes
        func mb(_ x: Double) -> Int { max(16 << 20, Int(Double(b) * x) / 1_048_576 * 1_048_576) }
        switch kind {
        case .ultra: maxEdge = 4096; decalEdge = nil; budgetBytes = mb(2); keepNormalAndSpecular = true; scalePercent = 100
        case .high: maxEdge = 2048; decalEdge = nil; budgetBytes = mb(1.5); keepNormalAndSpecular = true; scalePercent = 100
        case .balanced: maxEdge = 2048; decalEdge = 1024; budgetBytes = mb(1); keepNormalAndSpecular = false; scalePercent = 100
        case .performance: maxEdge = 1024; decalEdge = 512; budgetBytes = mb(0.75); keepNormalAndSpecular = false; scalePercent = 100
        case .lowMemory: maxEdge = 1024; decalEdge = 512; budgetBytes = mb(0.5); keepNormalAndSpecular = false; scalePercent = 50
        case .extreme: maxEdge = 512; decalEdge = 256; budgetBytes = mb(0.25); keepNormalAndSpecular = false; scalePercent = 25
        case .custom: maxEdge = 2048; decalEdge = nil; budgetBytes = nil; keepNormalAndSpecular = false; scalePercent = 100
        }
    }

    /// Exact arithmetic for one example: a 4096×4096 DXT5 texture with a full mip chain, before → after this preset.
    var example: (before: Int, after: Int, edge: Int) {
        let before = TextureFormatInfo.chainBytes(format: 0x35545844, width: 4096, height: 4096, mips: 13) ?? 0
        var edge = 4096
        let limit = min(maxEdge, Int(4096 * scalePercent / 100))
        while edge > limit && edge > 64 { edge /= 2 }
        let mips = Int(log2(Double(edge))) + 1
        return (before, TextureFormatInfo.chainBytes(format: 0x35545844, width: edge, height: edge, mips: mips) ?? 0, edge)
    }

    var summary: String {
        let e = example
        var lines = ["Texture target: longest edge ≤ \(maxEdge) px" + (scalePercent < 100 ? ", and every texture scaled to \(Int(scalePercent)) % of its own size" : "") + (decalEdge.map { "; decals ≤ \($0) px" } ?? "")]
        lines.append("Mipmaps: kept; the largest levels are dropped, so the remaining chain stays valid. Textures without mipmaps are halved by block resampling.")
        lines.append("Formats: kept (DXT1/DXT5/BC4/BC5…); fully opaque DXT5 becomes DXT1 with identical pixels.")
        lines.append("Graphics-memory budget per texture file: " + (budgetBytes.map { GraphicsBudget.mb($0) } ?? "none") + (keepNormalAndSpecular ? "; normal and specular maps kept at full size" : ""))
        lines.append("Example: a 4096² DXT5 texture \(GraphicsBudget.mb(e.before)) → \(GraphicsBudget.mb(e.after)) (\(e.edge) px). Real savings depend on the mod; the analyzer shows them per file before you export.")
        lines.append("Quality: " + quality + " Processing: " + processing)
        return lines.joined(separator: "\n")
    }

    private var quality: String {
        switch kind {
        case .ultra, .high: return "near original; only oversized textures change."
        case .balanced: return "small loss on close-up textures."
        case .performance: return "visibly softer up close."
        case .lowMemory: return "soft; fine details are lost."
        case .extreme: return "blurry; for devices that otherwise cannot load the mod."
        case .custom: return "your settings."
        }
    }
    private var processing: String {
        switch kind {
        case .ultra, .high: return "fast (few textures change)."
        case .custom: return "depends on your settings."
        default: return "longer: most textures are rewritten, and the export is reopened and verified."
        }
    }
}
