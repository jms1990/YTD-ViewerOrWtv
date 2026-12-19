import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// User-adjustable processing defaults, shared by the Mod Analyzer and the settings screen.
enum StudioProcessingSettings {
    static let maxEdgeKey = "processing.maxTextureEdge"
    static let minEdgeKey = "processing.minTextureEdge"
    static let decalEdgeKey = "processing.decalTextureEdge"
    static let preserveNormalsKey = "processing.preserveNormalMaps"
    static let preserveSpecularKey = "processing.preserveSpecularMaps"
    static let embeddedKey = "processing.includeEmbeddedTextures"
    static let swappedMagicKey = "processing.allowSwappedRPFMagic"
    static let hashKey = "processing.hashFiles"
    static let resizeKey = "processing.resizeTexturesWithoutMips"
    static let filteredResampleKey = "processing.filteredResample"
    static let rebuildMipsKey = "processing.rebuildMips"
    static let convertKey = "processing.convertOpaqueDXT5"
    static let recompressKey = "processing.losslessRecompress"
    static let customEdgeKey = "processing.customMaxTextureEdge"
    /// Graphics-memory budget per texture dictionary in MB: 0 = no limit, -1 = automatic (device RAM based).
    static let budgetKey = "processing.graphicsBudgetMB"
    static let alternativesKey = "processing.useLowerResolutionFiles"
    /// Relative texture scale: 0 original, 1 = 50 %, 2 = 25 %, 3 = 12.5 % of each texture's own size.
    static let scaleKey = "processing.textureScaleSteps"
    /// Continuous relative scale in percent (0 or 100 = off).
    static let scalePercentKey = "processing.textureScalePercent"
    static let normalEdgeKey = "processing.normalMapEdge"
    static let specularEdgeKey = "processing.specularMapEdge"
    static let diffuseEdgeKey = "processing.diffuseEdge"
    static let presetKey = "processing.devicePreset"

    /// Every key the processing settings use (for undo/redo snapshots and reset).
    static var allKeys: [String] {
        [maxEdgeKey, minEdgeKey, decalEdgeKey, preserveNormalsKey, preserveSpecularKey, embeddedKey, swappedMagicKey, hashKey, resizeKey,
         convertKey, recompressKey, customEdgeKey, budgetKey, alternativesKey, scaleKey, scalePercentKey, normalEdgeKey, specularEdgeKey,
         diffuseEdgeKey, presetKey] + TextureUseCategory.allCases.map(categoryKey)
    }

    /// Writes a device preset into the stored settings (which is all the engine reads).
    static func apply(_ p: DevicePreset, _ d: UserDefaults = .standard) {
        d.set(p.kind.rawValue, forKey: presetKey)
        guard p.kind != .custom else { return }
        d.set(p.maxEdge, forKey: maxEdgeKey); d.set(0, forKey: customEdgeKey)
        d.set(0, forKey: scaleKey); d.set(p.scalePercent >= 100 ? 0 : p.scalePercent, forKey: scalePercentKey)
        d.set(p.budgetBytes.map { $0 / 1_048_576 } ?? 0, forKey: budgetKey)
        d.set(p.decalEdge ?? 0, forKey: decalEdgeKey)
        d.set(p.keepNormalAndSpecular, forKey: preserveNormalsKey); d.set(p.keepNormalAndSpecular, forKey: preserveSpecularKey)
        d.set(true, forKey: resizeKey); d.set(true, forKey: convertKey)
        for k in [normalEdgeKey, specularEdgeKey, diffuseEdgeKey] { d.set(0, forKey: k) }
        for c in TextureUseCategory.allCases { d.set(0, forKey: categoryKey(c)) }
    }

    /// One-tap presets. Each only sets the stored values below, which the engine reads; nothing else.
    enum Preset: String, CaseIterable, Identifiable {
        case original = "Original quality", automatic = "Automatic", qualityFirst = "Quality first", maximum = "Maximum compression"
        var id: String { rawValue }
        var explanation: String {
            switch self {
            case .original: return "No size limit, no scale, no budget: only lossless changes (page layout, opaque DXT5→DXT1, re-deflate)."
            case .automatic: return "2K limit and the automatic graphics-memory budget: textures are reduced only as far as needed to fit."
            case .qualityFirst: return "4K limit, 128 MB budget, normal and specular maps kept at full size."
            case .maximum: return "25 % scale, 512 px limit, 32 MB budget, decals 256 px. Smallest memory, visibly softer."
            }
        }
        func apply(_ d: UserDefaults = .standard) {
            let values: (edge: Int, scale: Int, budget: Int, decal: Int, keepMaps: Bool) = {
                switch self {
                case .original: return (0, 0, 0, 0, false)
                case .automatic: return (2048, 0, -1, 0, false)
                case .qualityFirst: return (4096, 0, 128, 0, true)
                case .maximum: return (512, 2, 32, 256, false)
                }
            }()
            d.set(values.edge, forKey: maxEdgeKey); d.set(0, forKey: customEdgeKey); d.set(values.scale, forKey: scaleKey)
            d.set(values.budget, forKey: budgetKey); d.set(values.decal, forKey: decalEdgeKey)
            d.set(values.keepMaps, forKey: preserveNormalsKey); d.set(values.keepMaps, forKey: preserveSpecularKey)
            d.set(true, forKey: resizeKey); d.set(true, forKey: convertKey)
        }
    }
    static func categoryKey(_ c: TextureUseCategory) -> String { "processing.categoryEdge." + String(describing: c) }
    /// 0 in maxEdgeKey means "original resolution" (no general size limit).
    static let originalEdge = 16384

    /// Automatic budget: 1/48 of this device's RAM, clamped to 32–256 MB. This is a heuristic, not the
    /// game's own limit (which its error message does not state); it is shown with its formula in Settings.
    static var automaticBudgetBytes: Int { GraphicsBudget.automaticBytes }
    static let edgeChoices = [8192, 4096, 2048, 1024, 512, 256, 128]
    static let budgetChoices = [16, 24, 32, 48, 64, 96, 128, 192, 256, 384, 512]

    static func options(_ d: UserDefaults = .standard) -> UniversalModEngine.Options {
        var o = UniversalModEngine.Options()
        let stored = d.object(forKey: maxEdgeKey) as? Int ?? 2048
        let custom = d.integer(forKey: customEdgeKey)
        let maxEdge = custom >= 64 ? custom : (stored == 0 ? originalEdge : stored)
        o.policy = TextureReductionPolicy(maxEdge: min(originalEdge, maxEdge))
        let minEdge = d.integer(forKey: minEdgeKey)
        o.policy.minEdge = minEdge == 0 ? 64 : minEdge
        let decal = d.integer(forKey: decalEdgeKey)
        o.policy.decalMaxEdge = decal == 0 ? nil : decal
        o.policy.preserveNormalMaps = d.bool(forKey: preserveNormalsKey)
        o.policy.preserveSpecularMaps = d.bool(forKey: preserveSpecularKey)
        o.policy.resample = d.object(forKey: resizeKey) as? Bool ?? true
        o.policy.convertOpaqueDXT5 = d.object(forKey: convertKey) as? Bool ?? true
        o.policy.filteredResample = d.object(forKey: filteredResampleKey) as? Bool ?? true
        o.policy.rebuildMips = d.bool(forKey: rebuildMipsKey)
        o.policy.scaleSteps = max(0, min(3, d.integer(forKey: scaleKey)))
        let pct = d.double(forKey: scalePercentKey)
        if pct > 0 && pct < 100 { o.policy.scalePercent = max(5, pct) }
        func edge(_ k: String) -> Int? { let v = d.integer(forKey: k); return v >= 16 ? v : nil }
        o.policy.normalMaxEdge = edge(normalEdgeKey)
        o.policy.specularMaxEdge = edge(specularEdgeKey)
        o.policy.diffuseMaxEdge = edge(diffuseEdgeKey)
        o.recompressResources = d.object(forKey: recompressKey) as? Bool ?? true
        let budget = d.integer(forKey: budgetKey)
        o.budget.perFileBytes = budget > 0 ? budget * 1_048_576 : (budget < 0 ? automaticBudgetBytes : nil)
        o.budget.useLowerResolutionAlternatives = d.object(forKey: alternativesKey) as? Bool ?? true
        for c in TextureUseCategory.allCases {
            let e = d.integer(forKey: categoryKey(c))
            if e >= 64 { o.budget.categoryMaxEdge[c] = e }
        }
        o.includeEmbeddedTextures = d.object(forKey: embeddedKey) as? Bool ?? true
        o.allowSwappedMagic = d.object(forKey: swappedMagicKey) as? Bool ?? true
        o.hashFiles = d.object(forKey: hashKey) as? Bool ?? true
        o.audio = AudioSettings.current(d)
        return o
    }
}

/// Settings section embedded in the appearance/settings screen.
struct ProcessingSettingsSection: View {
    @AppStorage(StudioProcessingSettings.maxEdgeKey) private var maxEdge = 2048
    @AppStorage(StudioProcessingSettings.minEdgeKey) private var minEdge = 64
    @AppStorage(StudioProcessingSettings.decalEdgeKey) private var decalEdge = 0
    @AppStorage(StudioProcessingSettings.preserveNormalsKey) private var preserveNormals = false
    @AppStorage(StudioProcessingSettings.preserveSpecularKey) private var preserveSpecular = false
    @AppStorage(StudioProcessingSettings.embeddedKey) private var embedded = true
    @AppStorage(StudioProcessingSettings.swappedMagicKey) private var swapped = true
    @AppStorage(StudioProcessingSettings.hashKey) private var hashFiles = true
    @AppStorage(StudioProcessingSettings.resizeKey) private var resize = true
    @AppStorage(StudioProcessingSettings.convertKey) private var convert = true
    @AppStorage(StudioProcessingSettings.filteredResampleKey) private var filtered = true
    @AppStorage(StudioProcessingSettings.rebuildMipsKey) private var rebuildMips = false
    @AppStorage(StudioProcessingSettings.recompressKey) private var recompress = true
    @AppStorage(StudioProcessingSettings.customEdgeKey) private var customEdge = 0
    @AppStorage(StudioProcessingSettings.budgetKey) private var budgetMB = 0
    @AppStorage(StudioProcessingSettings.alternativesKey) private var useAlternatives = true
    @AppStorage(StudioProcessingSettings.scaleKey) private var scaleSteps = 0

    var body: some View {
        Section {
            ForEach(StudioProcessingSettings.Preset.allCases) { preset in
                Button { preset.apply() } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apply preset: " + preset.rawValue)
                        Text(preset.explanation).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Picker("Texture scale", selection: $scaleSteps) {
                Text("Original (100 %)").tag(0)
                Text("50 %").tag(1)
                Text("25 %").tag(2)
                Text("12.5 %").tag(3)
            }
            Picker("Maximum texture size", selection: $maxEdge) {
                Text("Original resolution").tag(0)
                ForEach(StudioProcessingSettings.edgeChoices, id: \.self) { Text($0 >= 1024 ? "\($0 / 1024)K (\($0) px)" : "\($0) px").tag($0) }
            }
            HStack {
                Text("Custom maximum")
                Spacer()
                TextField("off", value: $customEdge, format: .number).keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(width: 90)
                Text("px").foregroundStyle(.secondary)
            }
            Picker("Graphics memory per texture file", selection: $budgetMB) {
                Text("No limit").tag(0)
                Text("Automatic (≈\(StudioProcessingSettings.automaticBudgetBytes / 1_048_576) MB)").tag(-1)
                ForEach(StudioProcessingSettings.budgetChoices, id: \.self) { Text("\($0) MB").tag($0) }
            }
            Toggle("Use the download's lower-resolution files first", isOn: $useAlternatives)
            ForEach(TextureUseCategory.allCases) { c in CategoryEdgePicker(category: c) }
            Picker("Never reduce below", selection: $minEdge) {
                ForEach([16, 32, 64, 128, 256], id: \.self) { Text("\($0) px").tag($0) }
            }
            Picker("Decal texture limit", selection: $decalEdge) {
                Text("Same as maximum").tag(0)
                ForEach([1024, 512, 256, 128], id: \.self) { Text("\($0) px").tag($0) }
            }
            Toggle("Resize textures that have no mipmaps", isOn: $resize)
            Toggle("Re-encode resized textures with a quality filter (decode, Lanczos, encode)", isOn: $filtered)
            Toggle("Generate mipmaps for resized textures that had none (+⅓ memory of the resized texture)", isOn: $rebuildMips).disabled(!filtered)
            Toggle("Convert fully opaque DXT5 textures to DXT1 (identical pixels, half size)", isOn: $convert)
            Toggle("Lossless recompression of GTA resources (YDR, YFT, YBN, YMAP…)", isOn: $recompress)
            Toggle("Keep normal maps at full size", isOn: $preserveNormals)
            Toggle("Keep specular maps at full size", isOn: $preserveSpecular)
            Toggle("Include textures embedded in models (YDR/YDD/YFT/YPT)", isOn: $embedded)
            Toggle("Open 7FPR archives (GTA V's own header byte order)", isOn: $swapped)
            Toggle("Hash files to find duplicates", isOn: $hashFiles)
        } header: {
            Text("Processing and optimisation defaults")
        } footer: {
            Text("Graphics memory per texture file: any texture dictionary (for example x64/textures/fxdecal.ytd in a blood mod) whose estimated graphics memory is above this budget is fixed before it reaches the game: first by using a smaller copy of the same file shipped in the download (same file name and the same texture names), otherwise by lowering its texture sizes until it fits. Automatic = 1/48 of this device's RAM, clamped to 32–256 MB, or the per-file limit learned from the port's own refusal (Black Port screen ▸ Game testing feedback) when that is lower; the game does not publish its limit, so pick the value that stops its warning. Custom maximum overrides the size picker when 64 px or more. Texture scale halves every texture relative to its own size (on top of the limits); 75 % is not offered because GTA V mip levels halve, so a 75 % texture would need every level re-encoded, which this app cannot do without quality loss. Category limits apply on top of the general limit; categories come from folder and file names. Originals are never modified. ")
            + Text("Textures with mipmaps are reduced by dropping their largest levels (no re-encoding). Textures without mipmaps (common in decal and blood mods) are decoded, filtered with Lanczos-3 (colour in linear light with premultiplied alpha, BC5 normal maps renormalised, cut-out alpha coverage kept) and encoded again in the same format (DXT1/DXT3/DXT5/BC4/BC5 and 8/16/32-bit). Each result is decoded and checked against the filtered image; if the check fails, the older block re-fit is used. BC7 has no encoder here and is kept. Formats whose layout is unknown (for example ETC) are always preserved. Memory figures are estimates from texture size, format and mip count, not runtime GPU measurements.")
        }
        AudioSettingsSection()
    }
}

private struct CategoryEdgePicker: View {
    let category: TextureUseCategory
    @AppStorage private var edge: Int
    init(category: TextureUseCategory) {
        self.category = category
        _edge = AppStorage(wrappedValue: 0, StudioProcessingSettings.categoryKey(category))
    }
    var body: some View {
        Picker("\(category.rawValue) limit", selection: $edge) {
            Text("Same as maximum").tag(0)
            ForEach([4096, 2048, 1024, 512, 256, 128], id: \.self) { Text("\($0) px").tag($0) }
        }
    }
}

/// Universal mod import, analysis and optimisation screen.
struct ModAnalyzerView: View {
    @Environment(\.dismiss) private var dismiss
    /// A mod already stored in the app (Storage Manager ▸ Re-optimise). It belongs to the Storage Manager:
    /// this screen never deletes it.
    var initialSource: URL? = nil
    @State private var source: URL?
    /// True when this screen staged `source` itself (and so may release it on close).
    @State private var ownsSource = false
    @State private var report: ModAnalysisReport?
    @State private var result: UniversalModEngine.OptimizeResult?
    @State private var status = ""
    @State private var busy = false
    @State private var cancel = CancelFlag()
    @State private var errorText: String?
    @State private var reportFile: URL?
    @State private var filter: ModFileCategory?

    var body: some View {
        NavigationStack {
            List {
                sourceSection
                if busy { progressSection }
                if let report { summarySection(report) }
                if let result { resultSection(result) }
                if let report { filesSection(report) }
            }
            .onAppear { if source == nil, let s = initialSource { source = s; ownsSource = false; analyze() } }
            .navigationTitle("Mod Analyzer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { cancel.set(); releaseSource(); dismiss() } }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                if busy {
                    cancel.set()
                    status = "iOS memory warning — stopping at the next safe checkpoint. Your original is unchanged."
                }
            }
            .alert("Mod Analyzer", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) { errorText = nil }
            } message: { Text(errorText ?? "") }
        }
    }

    private var sourceSection: some View {
        Section {
            Button { pick(folder: false) } label: { Label("Import mod file (ZIP, OIV, RPF, YTD, …)", systemImage: "square.and.arrow.down") }
                .disabled(busy)
            Button { pick(folder: true) } label: { Label("Import mod folder", systemImage: "folder") }
                .disabled(busy)
            if let source { Text(source.lastPathComponent).font(.footnote.monospaced()).textSelection(.enabled) }
        } header: { Text("Source") } footer: {
            Text("Every file is identified and sent to its own handler. Only texture data is ever changed; audio, collision, navigation, animation, scripts and plugins are analysed and kept byte-for-byte. Your original is never modified.")
        }
    }

    private var progressSection: some View {
        Section {
            HStack { ProgressView(); Text(status).font(.footnote).lineLimit(2) }
            Button("Cancel", role: .destructive) { cancel.set() }
        }
    }

    private func declaredPair(_ before: Int, _ after: Int) -> String {
        guard before > 0 else { return "—" }
        return after < before ? "\(mb(before)) → \(mb(after))" : "\(mb(before)) (not reduced)"
    }

    private func budgetLine(_ f: ModFileReport) -> String {
        var line = "\(f.path): \(mb(f.gpuBytes)) → \(mb(f.gpuBytesAfter))"
        if let alt = f.alternativePath { line += " using \(alt)" }
        line += f.fitsAfter == true ? " ✓ fits" : " ✗ still over"
        return line
    }

    private func mb(_ b: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .memory) }

    private func summarySection(_ r: ModAnalysisReport) -> some View {
        Section {
            LabeledContent("Files", value: "\(r.files.count)")
            LabeledContent("Total size", value: ByteCountFormatter.string(fromByteCount: r.totalBytes, countStyle: .file))
            LabeledContent("Texture GPU memory (est.)", value: mb(r.gpuBytes))
            LabeledContent("After optimisation (est.)", value: mb(r.gpuBytesAfter))
            LabeledContent("Graphics memory the game allocates", value: declaredPair(r.declaredBytes, r.declaredBytesAfter))
            LabeledContent("Reducible textures", value: "\(r.reducibleTextures)")
            if !r.overBudgetFiles.isEmpty {
                LabeledContent("Over graphics-memory budget", value: "\(r.overBudgetFiles.count) file(s)")
                LabeledContent("Still over after optimisation", value: "\(r.stillOverBudgetFiles.count)")
                LabeledContent("Lower-resolution copies found", value: "\(r.alternativesFound)")
                ForEach(r.overBudgetFiles) { f in
                    Text(budgetLine(f)).font(.caption).foregroundStyle(f.fitsAfter == true ? Color.green : Color.orange)
                }
            }
            if !r.duplicates.isEmpty { LabeledContent("Duplicate groups", value: "\(r.duplicates.count)") }
            if !r.unresolvedDependencies.isEmpty { LabeledContent("External references", value: "\(r.unresolvedDependencies.count)") }
            ForEach(r.counts.map { $0.0 }, id: \.self) { category in
                Button { filter = filter == category ? nil : category } label: {
                    HStack {
                        Text(category.rawValue)
                        Spacer()
                        Text("\(r.files.filter { $0.category == category }.count)").foregroundStyle(.secondary)
                    }
                }
            }
            Button { optimize() } label: { Label("Optimise textures and export", systemImage: "bolt.fill") }
                .disabled(busy || (r.reducibleTextures == 0 && r.overBudgetFiles.isEmpty))
            if let reportFile { ShareLink(item: reportFile) { Label("Share analysis report", systemImage: "doc.text") } }
        } header: { Text("Analysis") } footer: {
            Text("Change the size limit and texture rules in Settings ▸ Processing. \"Graphics memory the game allocates\" is read from each texture dictionary's RSC7 page flags (also copied into RPF archives) — the figure the game's \"needs … MB of graphics memory\" check is based on; a smaller file alone does not change it. Texture estimates come from dimensions, format and mip count. Neither is an in-game measurement.")
        }
    }

    private func resultSection(_ r: UniversalModEngine.OptimizeResult) -> some View {
        Section("Result") {
            if r.outputURL == nil {
                LabeledContent("Textures found", value: "\(r.texturesSeen)")
                LabeledContent("Texture GPU memory (est.)", value: mb(r.gpuBytesBefore))
                LabeledContent("Graphics memory the game allocates", value: declaredPair(r.declaredBefore, r.declaredBefore))
                Text("Nothing was reduced with the current settings. Each file's reason is listed below; lower the maximum texture size in Settings ▸ Processing to reduce more.").font(.footnote).foregroundStyle(.secondary)
            }
            if let out = r.outputURL {
                LabeledContent("Textures reduced", value: "\(r.texturesReduced) of \(r.texturesSeen)")
                if r.overBudgetBefore > 0 {
                    LabeledContent("Over budget before → after", value: "\(r.overBudgetBefore) → \(r.overBudgetAfter)")
                    LabeledContent("Lower-resolution copies used", value: "\(r.alternativesUsed)")
                }
                LabeledContent("Saved", value: "\(ByteCountFormatter.string(fromByteCount: r.savedBytes, countStyle: .file)) (\(String(format: "%.1f", r.savedPercent))%), texture memory \(String(format: "%.1f", r.gpuBytesBefore > 0 ? Double(r.gpuBytesBefore - r.gpuBytesAfter) / Double(r.gpuBytesBefore) * 100 : 0))% lower")
                LabeledContent("Changed files", value: "\(r.changedFiles.count)")
                LabeledContent("Preserved files", value: "\(r.preservedFiles)")
                LabeledContent("Texture GPU memory (est.)", value: "\(mb(r.gpuBytesBefore)) → \(mb(r.gpuBytesAfter))")
                LabeledContent("Graphics memory the game allocates", value: declaredPair(r.declaredBefore, r.declaredAfter))
                LabeledContent("Mod size", value: "\(ByteCountFormatter.string(fromByteCount: r.inputBytes, countStyle: .file)) → \(ByteCountFormatter.string(fromByteCount: r.outputBytes, countStyle: .file))")
                Text(out.lastPathComponent).font(.footnote.monospaced())
                SaveToFilesButton(title: "Save optimised mod to Files", filename: out.lastPathComponent, source: .file(out), onSaved: { StudioStorage.exportSaved($0, policy: .current()) })
                ShareLink(item: out) { Label("Share", systemImage: "square.and.arrow.up") }
            }
            if let i = r.integrity { integrityView(i) }
            ForEach(Array(r.log.enumerated()), id: \.offset) { Text($0.element).font(.caption) }
        }
    }

    @ViewBuilder
    private func integrityView(_ i: IntegrityReport) -> some View {
        Text("Export check (\(i.purpose.rawValue)): " + i.summary).font(.caption.weight(.semibold)).foregroundStyle(i.passed ? Color.green : Color.red)
        ForEach(i.issues.prefix(40)) { issue in
            Text("L\(issue.level) \(issue.error ? "✗" : "⚠︎") \(issue.path.isEmpty ? "mod" : issue.path): \(issue.message)")
                .font(.caption2).foregroundStyle(issue.error ? Color.red : Color.orange)
        }
    }

    private func filesSection(_ r: ModAnalysisReport) -> some View {
        Section(filter?.rawValue ?? "All files") {
            ForEach(r.files.filter { filter == nil || $0.category == filter }) { f in
                DisclosureGroup {
                    ForEach(Array(f.details.prefix(60).enumerated()), id: \.offset) { Text($0.element).font(.caption) }
                    ForEach(Array(f.warnings.enumerated()), id: \.offset) { Label($0.element, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange) }
                    if !f.dependencies.isEmpty { Text("Depends on: " + f.dependencies.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.path).font(.footnote.monospaced()).lineLimit(2)
                        Text(f.summary.isEmpty ? f.category.rawValue : f.summary).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    /// Files are copied into app storage first (Milestone 22 rule: never depend on a provider URL later).
    /// Folders cannot be copied by iOS; their security-scoped URL is used and the engines hold the scope.
    /// The staged copy of a picked file is temporary: it goes when the screen closes (unless the storage
    /// policy keeps imports). A picked folder is read in place and is never touched.
    private func releaseSource() {
        if let source, ownsSource { StudioStorage.release(importedCopy: source, policy: .current(), keepAnswer: false) }
    }

    private func pick(folder: Bool) {
        ModDocumentPicker.present(folder: folder, multiple: false) { urls in
            guard let picked = urls.first else { return }
            releaseSource()
            report = nil; result = nil; filter = nil
            if folder { source = picked; ownsSource = false; analyze(); return }
            busy = true; status = "Copying \(picked.lastPathComponent) into app storage…"
            Task.detached(priority: .userInitiated) {
                do {
                    let staged = try ImportStager.stage(picked)
                    await MainActor.run { source = staged; ownsSource = true; busy = false; analyze() }
                } catch {
                    await MainActor.run { busy = false; errorText = error.localizedDescription }
                }
            }
        }
    }

    private func analyze() {
        guard let source else { return }
        let options = StudioProcessingSettings.options()
        let flag = CancelFlag(); cancel = flag
        busy = true; status = "Starting…"
        Task.detached(priority: .userInitiated) {
            do {
                let r = try UniversalModEngine.analyze(source, options: options, cancel: flag) { s in Task { @MainActor in status = s } }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(source.deletingPathExtension().lastPathComponent)_analysis.md")
                try? r.markdown.write(to: file, atomically: true, encoding: .utf8)
                await MainActor.run { report = r; reportFile = file; busy = false }
            } catch {
                await MainActor.run { busy = false; errorText = error.localizedDescription }
            }
        }
    }

    private func optimize() {
        guard let source else { return }
        let options = StudioProcessingSettings.options()
        let flag = CancelFlag(); cancel = flag
        busy = true; status = "Optimising…"
        Task.detached(priority: .userInitiated) {
            do {
                // Exports wait in the app's Exports folder until saved; the Storage Manager lists them.
                let out = try StudioStorage.makeExportDirectory()
                let r = try UniversalModEngine.optimize(source, outputDirectory: out, options: options, cancel: flag) { s in Task { @MainActor in status = s } }
                await MainActor.run { result = r; busy = false }
            } catch {
                await MainActor.run { busy = false; errorText = error.localizedDescription }
            }
        }
    }
}


/// Audio quality for AWC/WAV (Settings ▸ Processing): applied by every optimiser that uses the universal engine.
struct AudioSettingsSection: View {
    @State private var settings = AudioSettings.current()

    var body: some View {
        Section {
            Picker("Audio quality", selection: Binding(get: { settings.quality }, set: { q in
                settings = q == .custom ? { var c = settings; c.quality = .custom; return c }() : AudioSettings.preset(q); settings.save()
            })) {
                ForEach(AudioQuality.allCases) { Text($0.rawValue).tag($0) }
            }
            Text(settings.quality.explanation).font(.caption).foregroundStyle(.secondary)
            if settings.quality == .custom {
                Toggle("Convert PCM streams to GTA ADPCM (4:1, lossy)", isOn: bind(\.convertPCMToADPCM))
                Picker("Highest sample rate", selection: bind(\.maxSampleRate)) {
                    Text("Keep").tag(0)
                    ForEach([48_000, 44_100, 32_000, 24_000, 22_050, 16_000, 11_025], id: \.self) { Text("\($0) Hz").tag($0) }
                }
                Picker("Never below", selection: bind(\.minSampleRate)) {
                    ForEach([22_050, 16_000, 11_025, 8_000], id: \.self) { Text("\($0) Hz").tag($0) }
                }
                Toggle("WAV: convert 24/32-bit and float to 16-bit", isOn: bind(\.wavTo16Bit))
                Stepper(value: Binding(get: { (settings.maxOutputBytes ?? 0) >> 20 }, set: { settings.maxOutputBytes = $0 > 0 ? $0 << 20 : nil; settings.save() }), in: 0...512) {
                    LabeledContent("Maximum AWC size", value: settings.maxOutputBytes.map { "\($0 >> 20) MB" } ?? "No limit")
                }
                Stepper(value: bind(\.memoryBudgetMB), in: 0...1024, step: 8) {
                    LabeledContent("Decoded audio budget per file", value: settings.memoryBudgetMB > 0 ? "\(settings.memoryBudgetMB) MB" : "No limit")
                }
            }
        } header: { Text("Audio (gun sounds, vehicles, AWC/WAV)") } footer: {
            Text("Unencrypted PC AWC containers are rebuilt stream by stream, loose or inside OIV/ZIP packages and RPF archives. Duration, stream IDs, markers and every other chunk are kept; a stream with loop or granular timing data is never resampled. Each output is re-read and decoded before it is used, and kept only if it is smaller. Encrypted (base-game) and multichannel music AWCs, REL/dat sound definitions, OGG and MP3 are preserved. Not tested in Black Port.")
        }
    }

    private func bind<T>(_ k: WritableKeyPath<AudioSettings, T>) -> Binding<T> {
        Binding(get: { settings[keyPath: k] }, set: { settings[keyPath: k] = $0; settings.save() })
    }
}
