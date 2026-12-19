import SwiftUI
import UIKit
import ZIPFoundation

@MainActor
final class ModOptimizerModel: ObservableObject {
    enum Phase { case importing, scanned, preview, running, results }

    @Published var phase: Phase = .importing
    @Published var records: [AnalysisRecord] = []
    @Published var settings = OptimizationSettings()
    @Published var isScanning = false
    @Published var statusLine = ""
    @Published var done = 0
    @Published var total = 0
    @Published var results: [FileResult] = []
    @Published var exportURL: URL?
    @Published var isBuildingExport = false
    @Published var manifestURL: URL?
    @Published var errorMessage: String?
    @Published var history: [ProjectRecord] = ModProjectStore.loadAll()
    private var cancel = CancelFlag()
    @Published private(set) var startedAt = Date()
    /// Files inside the record being processed, measured as they finish (path -> item). Cleared per record.
    @Published var live: [String: ModOptimizerEngine.LiveItem] = [:]
    @Published var liveRecord = ""

    let importer = ModImportCoordinator()

    func scan() {
        guard !isScanning, !importer.items.isEmpty else { return }
        do { try StudioMemory.requireHeadroom(for: "scanning imported mods") }
        catch { errorMessage = error.localizedDescription; return }
        isScanning = true
        let items = importer.items, settings = settings
        Task.detached(priority: .userInitiated) { [weak self] in
            let recs = ModAnalyzer.analyze(items, settings: settings) { line in Task { @MainActor in self?.statusLine = line } }
            await MainActor.run {
                self?.records = recs
                self?.phase = .scanned
                self?.isScanning = false
            }
        }
    }

    /// Re-plans using the current intensity. Reads files only; nothing is written (dry run).
    func replan() {
        let items = importer.items, settings = settings
        let old = Dictionary(uniqueKeysWithValues: records.map { ($0.id, $0.excluded) })
        Task.detached(priority: .userInitiated) { [weak self] in
            var recs = ModAnalyzer.analyze(items, settings: settings) { _ in }
            for i in recs.indices { recs[i].excluded = old[recs[i].id] ?? false }
            await MainActor.run { self?.records = recs }
        }
    }

    func start() {
        guard phase != .running else { return }
        do { try StudioMemory.requireHeadroom(for: "starting mod optimization") }
        catch { errorMessage = error.localizedDescription; return }
        phase = .running; results = []; done = 0; live = [:]; liveRecord = ""
        let recs = records, settings = settings
        total = recs.filter { !$0.excluded }.count
        cancel = CancelFlag(); startedAt = Date()
        let out = ModProjectStore.optimizedRoot(for: importer.projectID)
        try? FileManager.default.removeItem(at: out)
        let flag = cancel
        Task.detached(priority: .userInitiated) { [weak self] in
            let final = ModOptimizerEngine.run(records: recs, settings: settings, outputRoot: out, cancel: flag, live: { item in
                Task { @MainActor in
                    guard let self else { return }
                    if self.liveRecord != item.record { self.liveRecord = item.record; self.live = [:] }
                    self.live[item.path] = item
                }
            }) { idx, tot, line, res in
                Task { @MainActor in
                    self?.done = idx; self?.total = tot; self?.statusLine = line
                    if let res { self?.results.append(res); self?.live = [:]; self?.liveRecord = "" }
                }
            }
            await MainActor.run { self?.finish(final) }
        }
    }

    func cancelRun() { cancel.set(); statusLine = "Cancelling: stopping at the next safe point, nothing partial is exported…" }

    /// Finished files plus the measured files inside the one in progress.
    var measuredTotals: (before: Int64, after: Int64, inner: Int, declaredBefore: Int, declaredAfter: Int) {
        let b = results.reduce(Int64(0)) { $0 + $1.originalSize }, a = results.reduce(Int64(0)) { $0 + $1.outputSize }
        let items = Array(live.values)
        let lb = items.reduce(Int64(0)) { $0 + $1.bytesBefore }, la = items.reduce(Int64(0)) { $0 + $1.bytesAfter }
        let db = results.reduce(0) { $0 + ($1.declaredBefore ?? 0) } + items.reduce(0) { $0 + ($1.declaredBefore ?? 0) }
        let da = results.reduce(0) { $0 + ($1.declaredAfter ?? $1.declaredBefore ?? 0) } + items.reduce(0) { $0 + ($1.declaredAfter ?? $1.declaredBefore ?? 0) }
        return (b + lb, a + la, items.count, db, da)
    }

    private func finish(_ final: [FileResult]) {
        results = final
        let name = importer.items.first.map { ($0.relativePath as NSString).deletingPathExtension } ?? "Project"
        let record = ProjectRecord(id: importer.projectID, name: importer.items.count > 1 ? "\(name) + \(importer.items.count - 1) more" : name,
                                   date: Date(), intensity: settings.intensity, results: final)
        do {
            try ModProjectStore.save(record)
            let manifest = ModProjectStore.root(for: record.id).appendingPathComponent("manifest.json")
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(record).write(to: manifest, options: .atomic)
            manifestURL = manifest
        } catch { errorMessage = "Results could not be saved: \(error.localizedDescription)" }
        history = ModProjectStore.loadAll()
        phase = .results
    }

    /// Builds the file to export from the OPTIMIZED output (never the originals), off the main thread.
    /// One output file is exported as-is (name and extension preserved); several become a verified ZIP.
    func buildExport() {
        guard !isBuildingExport else { return }
        isBuildingExport = true
        exportURL = nil
        let src = ModProjectStore.optimizedRoot(for: importer.projectID)
        let tag = String(importer.projectID.uuidString.prefix(6))
        Task.detached(priority: .userInitiated) { [weak self] in
            let built: Result<URL, Error> = Result { try ModExportBuilder.build(from: src, tag: tag) }
            await MainActor.run {
                guard let self else { return }
                self.isBuildingExport = false
                switch built {
                case .success(let url): self.exportURL = url
                case .failure(let error): self.errorMessage = "Export failed: \(error.localizedDescription)"
                }
            }
        }
    }

    func newProject() { newProject(keep: nil) }

    func newProject(keep: Bool?) {
        releaseImport(keep: keep)
        importer.reset(); records = []; results = []; exportURL = nil; manifestURL = nil; phase = .importing
    }

    /// The imported copy of this project (Projects/<id>/original), if it still exists.
    var importedCopy: URL? {
        let u = importer.originalRoot
        return FileManager.default.fileExists(atPath: u.path) ? u : nil
    }

    /// Storage policy when leaving the project. `keep` is the user's answer under "Ask before keeping".
    func releaseImport(keep: Bool?) {
        guard let u = importedCopy else { return }
        StudioStorage.release(importedCopy: u, policy: .current(), keepAnswer: keep)
    }

    /// After the export was saved to Files: under "temporary processing" the app's export copies are removed.
    func exportSaved(_ url: URL) -> Bool {
        let policy = StoragePolicy.current()
        guard policy.deletesExportAfterSave else { return false }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())   // YTDStudio-Export-<id>/
        try? FileManager.default.removeItem(at: ModProjectStore.optimizedRoot(for: importer.projectID))
        return true
    }
}

struct ModOptimizerView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = ModOptimizerModel()
    @State private var showHistory = false
    @State private var askKeep = false

    private var keepQuestion: String {
        let size = model.importedCopy.map { ByteCountFormatter.string(fromByteCount: StudioStorage.measure($0).bytes, countStyle: .file) } ?? ""
        return "Keep the imported mod (\(size)) in the app?"
    }

    private func close() {
        if StoragePolicy.current() == .askEachTime, model.importedCopy != nil { askKeep = true; return }
        model.releaseImport(keep: nil)
        dismiss()
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.04, green: 0.07, blue: 0.14).ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        stepper
                        switch model.phase {
                        case .importing: ImportStep(model: model, imp: model.importer)
                        case .scanned: ScanStep(model: model)
                        case .preview: PreviewStep(model: model)
                        case .running: RunStep(model: model)
                        case .results: ResultsStep(model: model)
                        }
                    }.padding(16)
                }
            }
            .navigationTitle("Mod Optimizer").navigationBarTitleDisplayMode(.inline)
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                if model.phase == .running { model.cancelRun() }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { close() }.disabled(model.phase == .running) }
                ToolbarItem(placement: .primaryAction) { Button { showHistory = true } label: { Image(systemName: "clock.arrow.circlepath") }.accessibilityLabel("History") }
            }
            .sheet(isPresented: $showHistory) { HistoryView(model: model) }
            .confirmationDialog(keepQuestion, isPresented: $askKeep, titleVisibility: .visible) {
                Button("Keep in YTD Studio") { model.releaseImport(keep: true); dismiss() }
                Button("Delete the imported copy", role: .destructive) { model.releaseImport(keep: false); dismiss() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Your original in Files is not affected either way. Kept mods are listed in Mod Storage Manager.") }
            .alert("Problem", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(model.errorMessage ?? "") }
        }
        .preferredColorScheme(.dark)
    }

    private var stepper: some View {
        let names = ["Import", "Scan", "Preview", "Optimize", "Results"]
        let current: Int = { switch model.phase { case .importing: 0; case .scanned: 1; case .preview: 2; case .running: 3; case .results: 4 } }()
        return HStack(spacing: 6) {
            ForEach(names.indices, id: \.self) { i in
                Text(names[i]).font(.system(size: 10, weight: .bold)).frame(maxWidth: .infinity).padding(.vertical, 6)
                    .background(i == current ? Color.cyan : Color.white.opacity(i < current ? 0.14 : 0.06), in: Capsule())
                    .foregroundStyle(i == current ? .black : .white.opacity(0.7))
            }
        }
    }
}

/// One line describing the graphics-memory settings shared with Settings ▸ Processing.
private func declaredLine(_ before: Int, _ after: Int) -> String {
    "Graphics memory the game allocates: \(GraphicsBudget.mb(before)) → \(GraphicsBudget.mb(after))" + (after < before ? "" : " — NOT reduced")
}

private func declaredReduced(_ results: [FileResult]) -> Bool {
    let pairs = results.compactMap { r -> (Int, Int)? in guard let b = r.declaredBefore, let a = r.declaredAfter else { return nil }; return (b, a) }
    return !pairs.isEmpty && pairs.reduce(0) { $0 + $1.1 } < pairs.reduce(0) { $0 + $1.0 }
}

/// Totals of the memory the game is told to allocate (RSC7 page flags), kept apart from file sizes:
/// a smaller download is not a smaller graphics-memory requirement.
private func declaredTotals(_ results: [FileResult]) -> String {
    let pairs = results.compactMap { r -> (Int, Int)? in guard let b = r.declaredBefore, let a = r.declaredAfter else { return nil }; return (b, a) }
    guard !pairs.isEmpty else { return "No texture dictionaries: graphics memory not affected." }
    let before = pairs.reduce(0) { $0 + $1.0 }, after = pairs.reduce(0) { $0 + $1.1 }
    if after >= before { return "Graphics memory the game allocates: \(GraphicsBudget.mb(before)) — NOT reduced. A smaller file does not lower it; set a size limit or budget in Settings ▸ Processing." }
    let pct = Double(before - after) / Double(before) * 100
    return "Graphics memory the game allocates: \(GraphicsBudget.mb(before)) → \(GraphicsBudget.mb(after)) (\(String(format: "%.0f", pct))% less, from the files' page flags; not an in-game measurement)"
}

private func budgetSummary() -> String {
    let budget = StudioProcessingSettings.options().budget
    var text = "Graphics-memory budget per texture file: "
    if let limit = budget.perFileBytes {
        text += GraphicsBudget.mb(limit)
        if budget.useLowerResolutionAlternatives { text += " • the download's lower-resolution files are used first" }
    } else {
        text += "no limit"
    }
    if !budget.categoryMaxEdge.isEmpty {
        let parts: [String] = budget.categoryMaxEdge.map { entry in "\(entry.key.rawValue) \(entry.value) px" }
        text += " • category limits: " + parts.sorted().joined(separator: ", ")
    }
    return text + ". Change in Settings ▸ Processing."
}

private func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

private func measuredLine(_ before: Int64, _ after: Int64, inner: Int) -> String {
    if before == 0 { return "Measuring: the first file inside the mod is still being processed…" }
    let saved = before - after
    let tail = saved >= 0 ? "\(bytes(saved)) saved" : "\(bytes(-saved)) larger"
    return "Measured so far: \(bytes(before)) → \(bytes(after)) (\(tail))" + (inner > 0 ? " • \(inner) file(s) inside the current mod" : "")
}

private func declaredProgressLine(_ before: Int, _ after: Int) -> String {
    let f = { (b: Int) in ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .memory) }
    return after < before ? "Graphics memory the game allocates: \(f(before)) → \(f(after))" : "Graphics memory the game allocates: \(f(before)) (not reduced yet)"
}
private func card<C: View>(@ViewBuilder _ content: () -> C) -> some View {
    VStack(alignment: .leading, spacing: 10, content: content).padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 14))
}

// MARK: Step 1 — Import

private struct ImportStep: View {
    @ObservedObject var model: ModOptimizerModel
    @ObservedObject var imp: ModImportCoordinator
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button { imp.pickFiles() } label: {
                Label("Import Mods to Optimize", systemImage: "square.and.arrow.down.fill")
                    .font(.system(size: 17, weight: .heavy)).frame(maxWidth: .infinity).padding(.vertical, 18)
                    .background(Color.cyan, in: RoundedRectangle(cornerRadius: 14)).foregroundStyle(.black)
            }.disabled(imp.isImporting)
            Text("Opens the iOS Files browser. Select several files at once. Originals are copied into the app and never modified.")
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.6))
            Button { imp.pickFolder() } label: {
                Label("Import a folder instead", systemImage: "folder").font(.system(size: 13, weight: .semibold))
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
            }.disabled(imp.isImporting)

            if imp.isImporting { HStack { ProgressView(); Text(imp.statusLine).font(.system(size: 12)) } }
            if !imp.errors.isEmpty {
                card {
                    Label("\(imp.errors.count) problem(s)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.system(size: 13, weight: .bold))
                    ForEach(imp.errors, id: \.self) { Text($0).font(.system(size: 11)).foregroundStyle(.white.opacity(0.75)) }
                }
            }
            if imp.items.isEmpty && !imp.isImporting {
                card {
                    Text("No files imported yet").font(.system(size: 14, weight: .bold))
                    Text("Optimized for real: YTD textures (all known formats), textures inside YDR/YDD/YFT/YPT, loose DDS, RPF archives (nested), OIV and ZIP packages (contents, nested), 7Z/RAR/TAR/CAB contents, lossless RSC7 recompression of every GTA resource, PNG/JPEG. Everything else is analyzed and preserved byte-for-byte.")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                }
            } else if !imp.items.isEmpty {
                card {
                    HStack { Text("\(imp.items.count) file(s) • \(bytes(imp.items.reduce(0) { $0 + $1.size }))").font(.system(size: 14, weight: .bold)); Spacer() }
                    ForEach(imp.items) { item in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(item.relativePath).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                                Text("\(bytes(item.size)) • SHA-256 \(item.sha256.prefix(12))…").font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                            }
                            Spacer()
                            Button(role: .destructive) { imp.remove(item) } label: { Image(systemName: "xmark.circle.fill") }
                        }
                    }
                }
                Button { model.scan() } label: {
                    HStack { if model.isScanning { ProgressView() }; Text(model.isScanning ? model.statusLine : "Scan \(imp.items.count) file(s)") }
                        .font(.system(size: 15, weight: .bold)).frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                }.disabled(model.isScanning)
            }
        }
    }
}

// MARK: Step 2/3 — Scan report + configure

private struct ScanStep: View {
    @ObservedObject var model: ModOptimizerModel
    var body: some View {
        let recs = model.records
        let dupes = recs.filter { $0.duplicateOf != nil }
        let dupeBytes = dupes.reduce(Int64(0)) { $0 + $1.size }
        let actionable = recs.filter { $0.action != .none }.count
        VStack(alignment: .leading, spacing: 14) {
            card {
                Text("Scan report").font(.system(size: 15, weight: .heavy))
                Text("\(recs.count) files • \(bytes(recs.reduce(0) { $0 + $1.size })) • \(actionable) can be optimized • \(recs.count - actionable) preserved untouched")
                    .font(.system(size: 12)).foregroundStyle(.white.opacity(0.7))
                if !dupes.isEmpty {
                    Label("\(dupes.count) byte-identical duplicate(s) (SHA-256) — \(bytes(dupeBytes)) of redundant data. Nothing is deleted automatically.", systemImage: "doc.on.doc")
                        .font(.system(size: 11)).foregroundStyle(.yellow)
                }
            }
            card {
                Text("Optimization intensity").font(.system(size: 14, weight: .heavy))
                Slider(value: Binding(get: { Double(model.settings.intensity.rawValue) },
                                      set: { model.settings.intensity = OptimizationIntensity(rawValue: Int($0.rounded())) ?? .balanced }),
                       in: 0...4, step: 1) { editing in if !editing { model.replan() } }.tint(.cyan)
                HStack { ForEach(OptimizationIntensity.allCases) { Text($0.title).font(.system(size: 9, weight: model.settings.intensity == $0 ? .heavy : .regular)).frame(maxWidth: .infinity) } }
                Text(model.settings.intensity.summary).font(.system(size: 11)).foregroundStyle(.white.opacity(0.65))
                HStack {
                    Text("Texture size limit").font(.system(size: 12))
                    Spacer()
                    Picker("Texture size limit", selection: Binding(get: { model.settings.textureMaxEdgeOverride },
                                                                    set: { model.settings.textureMaxEdgeOverride = $0; model.replan() })) {
                        Text("Preset").tag(Int?.none)
                        ForEach([4096, 2048, 1024, 512, 256, 128], id: \.self) { Text("\($0) px").tag(Int?.some($0)) }
                    }.pickerStyle(.menu)
                }
                HStack {
                    Text("Never below").font(.system(size: 12))
                    Spacer()
                    Picker("Minimum edge", selection: Binding(get: { model.settings.textureMinEdge },
                                                              set: { model.settings.textureMinEdge = $0; model.replan() })) {
                        ForEach([32, 64, 128, 256], id: \.self) { Text("\($0) px").tag($0) }
                    }.pickerStyle(.menu)
                }
                Text("Textures larger than the limit are halved by dropping their top mip level(s): no re-encoding, all formats. Textures without mip chains, cube/volume textures and shared storage are preserved.")
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                Toggle("Optimize archive contents (ZIP/OIV/7Z/RAR…)", isOn: Binding(get: { model.settings.recompressArchives }, set: { model.settings.recompressArchives = $0; model.replan() })).font(.system(size: 12))
                Toggle("Copy untouched files into the output folder", isOn: $model.settings.copyUntouchedFiles).font(.system(size: 12))
                Text(budgetSummary()).font(.system(size: 10)).foregroundStyle(.cyan.opacity(0.8))
                Text("Sizes are measured from files on disk. Texture memory figures are estimates from size, format and mip count, not in-game measurements.").font(.system(size: 10)).foregroundStyle(.white.opacity(0.45))
            }
            ForEach(recs.indices, id: \.self) { i in
                let r = recs[i]
                card {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(r.relativePath).font(.system(size: 12, weight: .bold)).lineLimit(2)
                            Text("\(r.formatName) • \(bytes(r.size)) • \(r.category.rawValue) (by \(r.categoryBasis))").font(.system(size: 10)).foregroundStyle(.white.opacity(0.55))
                            if !r.contents.isEmpty { Text(r.contents).font(.system(size: 10)).foregroundStyle(.white.opacity(0.55)) }
                            Text(r.action.rawValue).font(.system(size: 11, weight: .semibold)).foregroundStyle(r.action == .none ? .white.opacity(0.5) : .cyan)
                            Text(r.reason).font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                            if let d = r.duplicateOf { Text("Identical to \(d)").font(.system(size: 10)).foregroundStyle(.yellow) }
                        }
                        Spacer()
                        Toggle("", isOn: Binding(get: { !model.records[i].excluded }, set: { model.records[i].excluded = !$0 })).labelsHidden()
                    }
                }
            }
            Button { model.phase = .preview } label: {
                Text("Preview Optimization").font(.system(size: 15, weight: .heavy)).frame(maxWidth: .infinity).padding(.vertical, 15)
                    .background(Color.cyan, in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(.black)
            }
            Button("Back to import") { model.phase = .importing }.font(.system(size: 12)).frame(maxWidth: .infinity)
        }
    }
}

// MARK: Dry-run preview

private struct PreviewStep: View {
    @ObservedObject var model: ModOptimizerModel
    var body: some View {
        let active = model.records.filter { !$0.excluded }
        VStack(alignment: .leading, spacing: 14) {
            card {
                Text("Dry run — nothing has been changed").font(.system(size: 15, weight: .heavy))
                Text("This is the exact plan the optimizer will follow. Savings are not predicted: real sizes are measured from the written files after processing.")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.65))
                Text(model.settings.intensity.summary).font(.system(size: 11)).foregroundStyle(.cyan)
            }
            ForEach(active) { r in
                card {
                    Text(r.relativePath).font(.system(size: 12, weight: .bold)).lineLimit(1)
                    Text(r.action == .none ? "Will remain untouched" : "Will: \(r.action.rawValue)").font(.system(size: 11)).foregroundStyle(r.action == .none ? .white.opacity(0.55) : .cyan)
                    Text(r.reason).font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                    if r.action == .ytdTextures || r.action == .archive || r.action == .image || r.action == .contents {
                        Text("Lossy changes apply. The original stays in the project and is not overwritten.").font(.system(size: 10)).foregroundStyle(.orange)
                    }
                }
            }
            Button { model.start() } label: {
                Text("Confirm and Optimize \(active.count) file(s)").font(.system(size: 15, weight: .heavy)).frame(maxWidth: .infinity).padding(.vertical, 15)
                    .background(Color.cyan, in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(.black)
            }
            Button("Back") { model.phase = .scanned }.font(.system(size: 12)).frame(maxWidth: .infinity)
        }
    }
}

// MARK: Run

private struct RunStep: View {
    @ObservedObject var model: ModOptimizerModel
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            card {
                Text("Optimizing…").font(.system(size: 15, weight: .heavy))
                ProgressView(value: Double(model.done), total: Double(max(1, model.total))).tint(.cyan)
                Text("\(model.done) of \(model.total) done • \(max(0, model.total - model.done)) remaining").font(.system(size: 12))
                Text(model.statusLine).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6)).lineLimit(2)
                let r = model.results
                let m = model.measuredTotals
                let before = m.before
                let elapsed = max(0.001, Date().timeIntervalSince(model.startedAt))
                Text(measuredLine(m.before, m.after, inner: m.inner)).font(.system(size: 11, weight: .semibold)).foregroundStyle(.cyan)
                if m.declaredBefore > 0 {
                    Text(declaredProgressLine(m.declaredBefore, m.declaredAfter)).font(.system(size: 11)).foregroundStyle(m.declaredAfter < m.declaredBefore ? Color.green : Color.orange)
                }
                Text("\(r.filter { $0.outcome == .optimized || $0.outcome == .partial }.count) optimized • \(r.filter { $0.outcome == .unchanged }.count) unchanged • \(r.filter { $0.outcome == .skipped }.count) skipped • \(r.filter { $0.outcome == .failed }.count) failed")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.75))
                Text("Speed: \(bytes(Int64(Double(before) / elapsed)))/s • stage: \(model.statusLine.isEmpty ? "starting" : "processing")").font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
            }
            Button(role: .destructive) { model.cancelRun() } label: { Text("Cancel safely").frame(maxWidth: .infinity).padding(.vertical, 12) }.buttonStyle(.bordered)
        }
    }
}

// MARK: Results + export

private struct ResultsStep: View {
    @ObservedObject var model: ModOptimizerModel
    var body: some View {
        let r = model.results
        let before = r.reduce(Int64(0)) { $0 + $1.originalSize }
        let after = r.reduce(Int64(0)) { $0 + $1.outputSize }
        let saved = before - after
        VStack(alignment: .leading, spacing: 14) {
            card {
                Text("Results (measured from files on disk)").font(.system(size: 15, weight: .heavy))
                Text("\(bytes(before)) → \(bytes(after))").font(.system(size: 22, weight: .heavy, design: .rounded)).foregroundStyle(.cyan)
                Text(saved >= 0 ? "\(bytes(saved)) saved • \(String(format: "%.1f", before > 0 ? Double(saved) / Double(before) * 100 : 0))%"
                                : "\(bytes(-saved)) larger (only files that converted format)").font(.system(size: 12, weight: .semibold))
                Text(declaredTotals(r)).font(.system(size: 12, weight: .semibold)).foregroundStyle(declaredReduced(r) ? Color.green : Color.orange)
                Text("\(r.filter { $0.outcome == .optimized }.count) optimized • \(r.filter { $0.outcome == .partial }.count) partially • \(r.filter { $0.outcome == .unchanged }.count) unchanged • \(r.filter { $0.outcome == .skipped }.count) skipped • \(r.filter { $0.outcome == .failed }.count) failed")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                Text("\"Verified\" means the output re-opened and passed this app's structural checks. It is not a guarantee the mod works in GTA V — test in a copy of your game.")
                    .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
            }
            ForEach(r) { f in
                card {
                    HStack {
                        Text(f.relativePath).font(.system(size: 12, weight: .bold)).lineLimit(1)
                        Spacer()
                        Text("\(f.outcome.rawValue) • \(f.validation.rawValue)").font(.system(size: 10, weight: .bold))
                            .foregroundStyle(f.outcome == .failed ? .red : (f.outcome == .optimized ? .green : (f.outcome == .partial ? .yellow : .white.opacity(0.6))))
                    }
                    Text("\(bytes(f.originalSize)) → \(bytes(f.outputSize))  (\(String(format: "%.2f", f.seconds))s)").font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                    if let b = f.declaredBefore, let a = f.declaredAfter {
                        Text(declaredLine(b, a)).font(.system(size: 10, weight: .semibold)).foregroundStyle(a < b ? Color.green : Color.orange)
                    }
                    Text(f.note).font(.system(size: 10)).foregroundStyle(.white.opacity(0.6))
                    if let details = f.details, !details.isEmpty {
                        DisclosureGroup("\(details.count) inner file(s)") {
                            ForEach(Array(details.prefix(400).enumerated()), id: \.offset) { Text($0.element).font(.system(size: 9, design: .monospaced)).foregroundStyle(.white.opacity(0.7)).frame(maxWidth: .infinity, alignment: .leading) }
                        }.font(.system(size: 11, weight: .semibold)).tint(.cyan)
                    }
                }
            }
            if let url = model.exportURL {
                card {
                    Text("Ready to export").font(.system(size: 13, weight: .heavy))
                    Text("\(url.lastPathComponent) • \(bytes(ModDocumentExporter.fileSize(url)))").font(.system(size: 11)).foregroundStyle(.white.opacity(0.7))
                }
                SaveToFilesButton(title: "Save to Files…", filename: url.lastPathComponent, source: .file(url), onSaved: { model.exportSaved($0) })
                ShareLink(item: url) { Label("Share…", systemImage: "square.and.arrow.up").frame(maxWidth: .infinity).padding(.vertical, 12) }.buttonStyle(.bordered)
            } else {
                Button { model.buildExport() } label: {
                    HStack { if model.isBuildingExport { ProgressView() }; Label(model.isBuildingExport ? "Preparing export…" : "Prepare optimized file for export", systemImage: "archivebox") }
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                }.buttonStyle(.borderedProminent).disabled(model.isBuildingExport)
            }
            if let m = model.manifestURL { ShareLink(item: m) { Label("Share manifest (hashes, sizes, settings)", systemImage: "doc.text").frame(maxWidth: .infinity).padding(.vertical, 12) }.buttonStyle(.bordered) }
            if model.importedCopy != nil {
                Button(role: .destructive) { model.releaseImport(keep: false) ; model.objectWillChange.send() } label: {
                    Label("Delete imported mod from the app now", systemImage: "trash").frame(maxWidth: .infinity).padding(.vertical, 12)
                }.buttonStyle(.bordered)
            }
            if StoragePolicy.current() == .askEachTime && model.importedCopy != nil {
                Button("Start a new project and keep the imported mod") { model.newProject(keep: true) }.frame(maxWidth: .infinity)
                Button("Start a new project and delete the imported mod") { model.newProject(keep: false) }.frame(maxWidth: .infinity)
            } else {
                Button("Start a new project") { model.newProject() }.frame(maxWidth: .infinity)
            }
            Text(StoragePolicy.current().explanation).font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
        }
    }
}

// MARK: Export builder (verified)

enum ModExportBuilder {
    static func regularFiles(under root: URL) throws -> [URL] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey],
                                                          options: [.skipsHiddenFiles]) else {
            throw EngineError("The optimized output folder could not be read.")
        }
        var out: [URL] = []
        for case let file as URL in walker {
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { out.append(file) }
        }
        return out
    }

    /// One optimized file is shared in place (no second full-size copy). Multiple files are
    /// assembled by the bounded-memory ZIP writer, then reopened and CRC-verified before sharing.
    static func build(from optimizedRoot: URL, tag: String) throws -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: optimizedRoot.path) else { throw EngineError("There is no optimized output to export.") }
        let files = try regularFiles(under: optimizedRoot)
        guard !files.isEmpty else { throw EngineError("The optimized output folder is empty, so there is nothing to export.") }

        if files.count == 1, let only = files.first {
            guard ModDocumentExporter.fileSize(only) > 0 else { throw EngineError("The optimized file is empty. Nothing was exported.") }
            return only
        }

        let dir = fm.temporaryDirectory.appendingPathComponent("YTDStudio-Export-\\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let zip = dir.appendingPathComponent("YTDStudio-Optimized-\\(tag).zip")
        do {
            let writer = try ZipArchiveWriter(creating: zip)
            for file in files {
                let relative = String(file.path.dropFirst(optimizedRoot.path.hasSuffix("/") ? optimizedRoot.path.count : optimizedRoot.path.count + 1))
                guard StudioFiles.isSafeRelativePath(relative) else { throw ZipError.unsafePath(relative) }
                try writer.add(path: relative, file: file, compress: true)
            }
            let completed = try writer.finish()
            guard ModDocumentExporter.fileSize(completed) > 0 else { throw EngineError("The ZIP was created empty. Nothing was exported.") }
            let archive = try ZipArchiveReader(url: completed)
            let archived = archive.entries.filter { !$0.isDirectory }
            guard archived.count == files.count else {
                throw EngineError("ZIP verification failed: \\(archived.count) of \\(files.count) files were archived.")
            }
            return completed
        } catch {
            try? fm.removeItem(at: dir)
            throw error
        }
    }
}

// MARK: History

private struct HistoryView: View {
    @ObservedObject var model: ModOptimizerModel
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                if model.history.isEmpty { Text("No optimization history yet.").foregroundStyle(.secondary) }
                ForEach(model.history) { p in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(p.name).font(.system(size: 14, weight: .bold))
                        Text("\(p.date.formatted(date: .abbreviated, time: .shortened)) • \(p.intensity.title)").font(.system(size: 11)).foregroundStyle(.secondary)
                        Text("\(bytes(p.originalTotal)) → \(bytes(p.outputTotal)) • \(bytes(p.saved)) saved (\(String(format: "%.1f", p.percent))%)").font(.system(size: 11))
                    }
                }.onDelete { idx in
                    for i in idx { ModProjectStore.delete(model.history[i].id) }
                    model.history = ModProjectStore.loadAll()
                }
            }
            .navigationTitle("History").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
