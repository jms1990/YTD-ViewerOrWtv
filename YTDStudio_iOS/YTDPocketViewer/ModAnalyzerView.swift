import SwiftUI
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
    static let convertKey = "processing.convertOpaqueDXT5"
    static let recompressKey = "processing.losslessRecompress"
    static let edgeChoices = [8192, 4096, 2048, 1024, 512, 256, 128]

    static func options(_ d: UserDefaults = .standard) -> UniversalModEngine.Options {
        var o = UniversalModEngine.Options()
        let maxEdge = d.integer(forKey: maxEdgeKey)
        o.policy = TextureReductionPolicy(maxEdge: maxEdge == 0 ? 2048 : maxEdge)
        let minEdge = d.integer(forKey: minEdgeKey)
        o.policy.minEdge = minEdge == 0 ? 64 : minEdge
        let decal = d.integer(forKey: decalEdgeKey)
        o.policy.decalMaxEdge = decal == 0 ? nil : decal
        o.policy.preserveNormalMaps = d.bool(forKey: preserveNormalsKey)
        o.policy.preserveSpecularMaps = d.bool(forKey: preserveSpecularKey)
        o.policy.resample = d.object(forKey: resizeKey) as? Bool ?? true
        o.policy.convertOpaqueDXT5 = d.object(forKey: convertKey) as? Bool ?? true
        o.recompressResources = d.object(forKey: recompressKey) as? Bool ?? true
        o.includeEmbeddedTextures = d.object(forKey: embeddedKey) as? Bool ?? true
        o.allowSwappedMagic = d.bool(forKey: swappedMagicKey)
        o.hashFiles = d.object(forKey: hashKey) as? Bool ?? true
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
    @AppStorage(StudioProcessingSettings.swappedMagicKey) private var swapped = false
    @AppStorage(StudioProcessingSettings.hashKey) private var hashFiles = true
    @AppStorage(StudioProcessingSettings.resizeKey) private var resize = true
    @AppStorage(StudioProcessingSettings.convertKey) private var convert = true
    @AppStorage(StudioProcessingSettings.recompressKey) private var recompress = true

    var body: some View {
        Section {
            Picker("Maximum texture size", selection: $maxEdge) {
                ForEach(StudioProcessingSettings.edgeChoices, id: \.self) { Text("\($0) px").tag($0) }
            }
            Picker("Never reduce below", selection: $minEdge) {
                ForEach([16, 32, 64, 128, 256], id: \.self) { Text("\($0) px").tag($0) }
            }
            Picker("Decal texture limit", selection: $decalEdge) {
                Text("Same as maximum").tag(0)
                ForEach([1024, 512, 256, 128], id: \.self) { Text("\($0) px").tag($0) }
            }
            Toggle("Resize textures that have no mipmaps", isOn: $resize)
            Toggle("Convert fully opaque DXT5 textures to DXT1 (identical pixels, half size)", isOn: $convert)
            Toggle("Lossless recompression of GTA resources (YDR, YFT, YBN, YMAP…)", isOn: $recompress)
            Toggle("Keep normal maps at full size", isOn: $preserveNormals)
            Toggle("Keep specular maps at full size", isOn: $preserveSpecular)
            Toggle("Include textures embedded in models (YDR/YDD/YFT/YPT)", isOn: $embedded)
            Toggle("Allow byte-swapped 7FPR archives", isOn: $swapped)
            Toggle("Hash files to find duplicates", isOn: $hashFiles)
        } header: {
            Text("Processing and optimisation defaults")
        } footer: {
            Text("Textures with mipmaps are reduced by dropping their largest levels (no re-encoding). Textures without mipmaps (common in decal and blood mods) are halved: DXT1/DXT5/BC4/BC5 blocks are re-fitted and uncompressed formats are box-filtered. BC7 textures without mipmaps need a full encoder and are kept. Formats whose layout is unknown (for example ETC) are always preserved. Memory figures are estimates from texture size, format and mip count, not runtime GPU measurements.")
        }
    }
}

/// Universal mod import, analysis and optimisation screen.
struct ModAnalyzerView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var source: URL?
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
            .navigationTitle("Mod Analyzer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { cancel.set(); dismiss() } }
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

    private func mb(_ b: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .memory) }

    private func summarySection(_ r: ModAnalysisReport) -> some View {
        Section {
            LabeledContent("Files", value: "\(r.files.count)")
            LabeledContent("Total size", value: ByteCountFormatter.string(fromByteCount: r.totalBytes, countStyle: .file))
            LabeledContent("Texture GPU memory (est.)", value: mb(r.gpuBytes))
            LabeledContent("After optimisation (est.)", value: mb(r.gpuBytesAfter))
            LabeledContent("Reducible textures", value: "\(r.reducibleTextures)")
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
                .disabled(busy || r.reducibleTextures == 0)
            if let reportFile { ShareLink(item: reportFile) { Label("Share analysis report", systemImage: "doc.text") } }
        } header: { Text("Analysis") } footer: {
            Text("Change the size limit and texture rules in Settings ▸ Processing. Estimates come from texture dimensions, format and mip count; actual in-game memory also depends on the game build and other loaded assets.")
        }
    }

    private func resultSection(_ r: UniversalModEngine.OptimizeResult) -> some View {
        Section("Result") {
            if r.outputURL == nil {
                LabeledContent("Textures found", value: "\(r.texturesSeen)")
                LabeledContent("Texture GPU memory (est.)", value: mb(r.gpuBytesBefore))
                Text("Nothing was reduced with the current settings. Each file's reason is listed below; lower the maximum texture size in Settings ▸ Processing to reduce more.").font(.footnote).foregroundStyle(.secondary)
            }
            if let out = r.outputURL {
                LabeledContent("Textures reduced", value: "\(r.texturesReduced) of \(r.texturesSeen)")
                LabeledContent("Changed files", value: "\(r.changedFiles.count)")
                LabeledContent("Preserved files", value: "\(r.preservedFiles)")
                LabeledContent("Texture GPU memory (est.)", value: "\(mb(r.gpuBytesBefore)) → \(mb(r.gpuBytesAfter))")
                LabeledContent("Mod size", value: "\(ByteCountFormatter.string(fromByteCount: r.inputBytes, countStyle: .file)) → \(ByteCountFormatter.string(fromByteCount: r.outputBytes, countStyle: .file))")
                Text(out.lastPathComponent).font(.footnote.monospaced())
                SaveToFilesButton(title: "Save optimised mod to Files", filename: out.lastPathComponent, source: .file(out))
                ShareLink(item: out) { Label("Share", systemImage: "square.and.arrow.up") }
            }
            ForEach(Array(r.log.enumerated()), id: \.offset) { Text($0.element).font(.caption) }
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
    private func pick(folder: Bool) {
        ModDocumentPicker.present(folder: folder, multiple: false) { urls in
            guard let picked = urls.first else { return }
            report = nil; result = nil; filter = nil
            if folder { source = picked; analyze(); return }
            busy = true; status = "Copying \(picked.lastPathComponent) into app storage…"
            Task.detached(priority: .userInitiated) {
                do {
                    let staged = try ImportStager.stage(picked)
                    await MainActor.run { source = staged; busy = false; analyze() }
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
                let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                let out = docs.appendingPathComponent("Optimized Mods", isDirectory: true)
                let r = try UniversalModEngine.optimize(source, outputDirectory: out, options: options, cancel: flag) { s in Task { @MainActor in status = s } }
                await MainActor.run { result = r; busy = false }
            } catch {
                await MainActor.run { busy = false; errorText = error.localizedDescription }
            }
        }
    }
}
