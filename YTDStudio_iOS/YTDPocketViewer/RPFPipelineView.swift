import SwiftUI

/// RPF texture workflow: open (nested) RPF -> list YTD textures -> select -> reduce -> rebuild all
/// archives -> validate -> Save to Files. The imported file is only read; output goes to
/// Documents/RPF Optimized/. Work runs off the main thread with progress and cancellation.
@MainActor
final class RPFPipelineModel: ObservableObject {
    enum Phase: Equatable { case diagnosing, needsMagicDecision, scanning, ready, running, done, failed }
    let sourceURL: URL
    @Published var phase: Phase = .diagnosing
    @Published var status = "Checking archive header…"
    @Published var error: String?
    @Published var magic: RPF7ArchiveEditor.MagicVariant?
    @Published var allowSwapped = false
    @Published var writeStandardMagic = false
    @Published var intensity: OptimizationIntensity = .balanced
    @Published var scan = PipelineScan()
    @Published var selected = Set<String>()            // PipelineTexture.id
    @Published var report: PipelineReport?
    private var cancel = CancelFlag()

    init(sourceURL: URL) { self.sourceURL = sourceURL }

    static let profiles: [OptimizationIntensity] = OptimizationIntensity.allCases.filter { $0.ytdMaxEdge != nil }

    var options: RPFTexturePipeline.Options {
        var o = RPFTexturePipeline.Options()
        o.allowSwappedMagic = allowSwapped
        o.outputMagic = writeStandardMagic ? .standard : nil
        o.policy = TextureReductionPolicy(maxEdge: intensity.ytdMaxEdge ?? 2048)
        return o
    }

    func diagnose() {
        let url = sourceURL
        Task.detached(priority: .userInitiated) { [weak self] in
            let scoped = url.startAccessingSecurityScopedResource()
            let variant = RPF7ArchiveEditor.diagnoseMagic(url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            await MainActor.run {
                guard let self else { return }
                self.magic = variant
                switch variant {
                case .standard?: self.rescan()
                case .swapped?: self.phase = .needsMagicDecision
                case nil:
                    self.phase = .failed
                    self.error = "This is not an editable RPF7 archive (encrypted AES/NG archives and damaged files are refused). The file was not changed."
                }
            }
        }
    }

    func rescan() {
        phase = .scanning; error = nil; report = nil
        let url = sourceURL, opts = options, flag = CancelFlag(); cancel = flag
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let s = try RPFTexturePipeline.scan(url, options: opts, cancel: flag) { line in Task { @MainActor in self?.status = line } }
                await MainActor.run {
                    guard let self else { return }
                    self.scan = s
                    self.selected = Set(s.ytds.flatMap(\.textures).filter { $0.keepReason == nil }.map(\.id))
                    self.phase = .ready
                }
            } catch {
                await MainActor.run { self?.fail(error) }
            }
        }
    }

    func run() {
        guard phase == .ready else { return }
        phase = .running; report = nil
        var opts = options
        var sel = [String: Set<Int>]()
        for y in scan.ytds { sel[y.path] = Set(y.textures.filter { selected.contains($0.id) }.map(\.index)) }
        opts.selection = sel
        let url = sourceURL, flag = CancelFlag(); cancel = flag
        let outDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("RPF Optimized", isDirectory: true)
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let r = try RPFTexturePipeline.optimize(url, outputDirectory: outDir, options: opts, cancel: flag) { line in Task { @MainActor in self?.status = line } }
                await MainActor.run { self?.report = r; self?.phase = .done }
            } catch {
                await MainActor.run { self?.fail(error) }
            }
        }
    }

    func stop() { cancel.set() }

    private func fail(_ e: Error) {
        if let ee = e as? RPF7ArchiveEditor.EditorError, case .cancelled = ee { phase = .ready; status = "Cancelled. Nothing was exported."; return }
        phase = .failed; error = e.localizedDescription
    }

    /// Rough estimate: each dropped top mip removes ~3/4 of the remaining data.
    func estimatedSaving(_ t: PipelineTexture) -> Int {
        let limit = intensity.ytdMaxEdge ?? 2048
        var w = t.width, h = t.height, bytes = t.bytes, drops = 0
        while max(w, h) > limit, drops < t.mips - 1, min(w, h) / 2 >= 64 { w /= 2; h /= 2; bytes /= 4; drops += 1 }
        return t.bytes - bytes
    }
}

struct RPFPipelineView: View {
    @StateObject private var model: RPFPipelineModel
    @Environment(\.dismiss) private var dismiss
    init(sourceURL: URL) { _model = StateObject(wrappedValue: RPFPipelineModel(sourceURL: sourceURL)) }

    private func bytes(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text(model.sourceURL.lastPathComponent).font(.system(size: 13, weight: .semibold, design: .monospaced))
                    Text("Your imported file is never modified. The result is a new archive.").font(.caption).foregroundStyle(.secondary)
                }
                if model.magic == .swapped { magicSection }
                if [RPFPipelineModel.Phase.ready, .running, .done].contains(model.phase) || !model.scan.archives.isEmpty {
                    settingsSection
                    archivesSection
                    texturesSection
                }
                actionSection
                if let r = model.report { resultSection(r) }
            }
            .navigationTitle("Optimize RPF Textures")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { model.stop(); dismiss() } } }
            .onAppear { if model.phase == .diagnosing { model.diagnose() } }
        }
    }

    private var magicSection: some View {
        Section("Non-standard header") {
            Label("This archive starts with \"7FPR\" instead of \"RPF7\": the signature bytes are in reverse order. The rest of the table of contents was checked and is valid.", systemImage: "exclamationmark.triangle.fill")
                .font(.caption).foregroundStyle(.orange)
            Toggle("Open it anyway (read-only)", isOn: $model.allowSwapped)
                .onChange(of: model.allowSwapped) { on in if on { model.rescan() } }
            if model.allowSwapped {
                Toggle("Write standard \"RPF7\" header in output", isOn: $model.writeStandardMagic)
                Text(model.writeStandardMagic
                     ? "Output outer archive gets the standard signature; nested archives keep theirs. Loaders that expect 7FPR may reject it."
                     : "Output keeps \"7FPR\", exactly like the original. Standard tools (OpenIV) will not open it.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var settingsSection: some View {
        Section("Quality profile") {
            Picker("Max texture edge", selection: $model.intensity) {
                ForEach(RPFPipelineModel.profiles) { p in Text("\(p.title) — \(p.ytdMaxEdge ?? 0)px").tag(p) }
            }
            .onChange(of: model.intensity) { _ in model.rescan() }
            .disabled(model.phase == .running)
            Text("Textures larger than the limit lose their top mip levels. Remaining mip levels are kept byte-for-byte, with no re-encoding and no new artifacts. Alpha channels and normal maps keep their original data.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var archivesSection: some View {
        Section("Archives (\(model.scan.archives.count))") {
            ForEach(model.scan.archives) { a in
                HStack {
                    Image(systemName: "shippingbox")
                    Text(a.path).font(.system(size: 11, design: .monospaced)).lineLimit(2)
                    Spacer()
                    Text("\(a.entries) entries\(a.magic == .swapped ? " • 7FPR" : "")").font(.caption2).foregroundStyle(.secondary)
                }
            }
            ForEach(model.scan.skipped, id: \.self) { Text($0).font(.caption2).foregroundStyle(.orange) }
        }
    }

    private var texturesSection: some View {
        ForEach(model.scan.ytds) { y in
            Section {
                if let e = y.parseError {
                    Label("Not parsed; preserved unchanged: \(e)", systemImage: "lock.fill").font(.caption).foregroundStyle(.orange)
                }
                ForEach(y.textures) { t in textureRow(t) }
            } header: {
                Text("\(y.path) • \(bytes(y.storedBytes))").textCase(nil)
            } footer: {
                if !y.textures.isEmpty {
                    HStack {
                        Button("All eligible") { for t in y.textures where t.keepReason == nil { model.selected.insert(t.id) } }
                        Button("None") { for t in y.textures { model.selected.remove(t.id) } }
                    }.font(.caption).disabled(model.phase == .running)
                }
            }
        }
    }

    private func textureRow(_ t: PipelineTexture) -> some View {
        let eligible = t.keepReason == nil
        return HStack(alignment: .top) {
            Image(systemName: model.selected.contains(t.id) ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(eligible ? Color.accentColor : .gray)
            VStack(alignment: .leading, spacing: 2) {
                Text(t.name + (t.likelyNormalMap ? "  (normal map)" : "")).font(.system(size: 12, weight: .semibold))
                Text("\(t.width)×\(t.height) • \(t.format) • \(t.mips) mips • \(bytes(t.bytes))").font(.system(size: 10, design: .monospaced))
                if let r = t.keepReason { Text("Preserved: \(r)").font(.caption2).foregroundStyle(.secondary) }
                else { Text("≈ \(bytes(model.estimatedSaving(t))) saved (estimate)").font(.caption2).foregroundStyle(.green) }
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard eligible, model.phase == .ready else { return }
            if model.selected.contains(t.id) { model.selected.remove(t.id) } else { model.selected.insert(t.id) }
        }
    }

    private var actionSection: some View {
        Section {
            switch model.phase {
            case .diagnosing, .scanning:
                HStack { ProgressView(); Text(model.status).font(.caption) }
            case .needsMagicDecision:
                Text("Choose how to handle the non-standard header above to continue.").font(.caption)
            case .ready:
                Button("Optimize \(model.selected.count) selected texture(s)") { model.run() }.disabled(model.selected.isEmpty)
                if model.status.hasPrefix("Cancelled") { Text(model.status).font(.caption).foregroundStyle(.orange) }
            case .running:
                HStack { ProgressView(); Text(model.status).font(.caption) }
                Button("Cancel", role: .destructive) { model.stop() }
            case .done:
                Button("Start over") { model.rescan() }
            case .failed:
                Label(model.error ?? "Failed.", systemImage: "xmark.octagon.fill").font(.caption).foregroundStyle(.red)
                if model.magic != nil { Button("Retry") { model.rescan() } }
            }
        }
    }

    @ViewBuilder private func resultSection(_ r: PipelineReport) -> some View {
        Section("Result") {
            if let out = r.outputURL {
                Label("Rebuilt and validated: \(r.rebuilt.joined(separator: ", "))", systemImage: "checkmark.seal.fill").foregroundStyle(.green).font(.caption)
                Text("\(r.reducedTextures) texture(s) reduced • texture data −\(bytes(r.textureBytesSaved))").font(.caption)
                Text("Archive: \(bytes(Int(r.inputBytes))) → \(bytes(Int(r.outputBytes))) (measured) • header \(r.outputMagic == .standard ? "RPF7" : "7FPR")").font(.caption)
                ForEach(r.results.filter(\.changed)) { y in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(y.path): \(bytes(y.bytesBefore)) → \(bytes(y.bytesAfter))").font(.system(size: 10, design: .monospaced))
                        ForEach(y.entries.filter(\.reduced)) { e in
                            Text("  \(e.name) \(e.oldWidth)×\(e.oldHeight) → \(e.newWidth)×\(e.newHeight) (\(e.format))").font(.system(size: 10, design: .monospaced))
                        }
                    }
                }
                SaveToFilesButton(title: "Save optimized mod to Files", filename: out.lastPathComponent, source: .file(out))
                ShareLink(item: out) { Label("Share", systemImage: "square.and.arrow.up") }
            } else {
                Text("Nothing needed changing at this limit, so no file was written.").font(.caption)
            }
        }
    }
}
