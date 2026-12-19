import SwiftUI
import UIKit

private func fileSize(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

// MARK: - Mod Storage Manager
//
// Lists what YTD Studio stores from file-system metadata only (names, sizes, dates): no file content is read to
// show the list. Duplicate detection reads 128 KB per same-sized file, in the background. Exports and deletes
// run off the main thread; nothing in use by a running job or an open screen can be deleted.

struct StorageManagerView: View {
    enum Sort: String, CaseIterable { case size = "Largest first", date = "Newest first", name = "Name" }
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass
    @AppStorage(StoragePolicy.key) private var policyRaw = StoragePolicy.temporaryOnly.rawValue
    @State private var report = StorageReport()
    @State private var scanning = false
    @State private var scanned = false
    @State private var duplicates: [String: String] = [:]
    @State private var pendingDelete: [StorageItem] = []
    @State private var confirmAll = false
    @State private var reviewTemporary = false
    @State private var details: StorageItem?
    @State private var reoptimize: URL?
    @State private var message: String?
    @State private var search = ""
    @State private var sort: Sort = .size
    @State private var selecting = false
    @State private var selected = Set<String>()
    @State private var exportJob: ExportJob?
    @State private var showDiagnostics = false
    @State private var standIn: URL?

    struct ExportJob: Identifiable {
        let id = UUID()
        var title: String
        var url: URL?
        var standIn: Bool
        var progress = ""
        var error: String?
        /// Only an export awaiting action may be removed after a verified save (storage policy).
        var deleteAfterSave = false
    }

    var body: some View {
        NavigationStack {
            List {
                totalsSection
                policySection
                ForEach(StorageItem.Kind.allCases, id: \.self) { kind in
                    let items = visible(kind)
                    if !items.isEmpty { kindSection(kind, items) }
                }
                if scanned && report.items.isEmpty { Text("YTD Studio isn't storing any mod files.").font(.footnote).foregroundStyle(.secondary) }
                cleanupSection
            }
            .searchable(text: $search, prompt: "Search stored files")
            .navigationTitle("Mod Storage Manager")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    Menu {
                        Picker("Sort", selection: $sort) { ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                    } label: { Image(systemName: "arrow.up.arrow.down") }
                    Button(selecting ? "Done" : "Select") { selecting.toggle(); if !selecting { selected.removeAll() } }
                    Button { refresh() } label: { Image(systemName: "arrow.clockwise") }.disabled(scanning)
                }
                if selecting {
                    ToolbarItemGroup(placement: .bottomBar) {
                        Button(role: .destructive) { pendingDelete = report.items.filter { selected.contains($0.id) } } label: { Label("Delete (\(selected.count))", systemImage: "trash") }
                            .disabled(selected.isEmpty)
                        Spacer()
                        Button { exportSelected() } label: { Label("Export (\(selected.count))", systemImage: "square.and.arrow.up") }
                            .disabled(selected.isEmpty)
                    }
                }
            }
            .onAppear { refresh() }
            .confirmationDialog(deleteTitle, isPresented: Binding(get: { !pendingDelete.isEmpty }, set: { if !$0 { pendingDelete = [] } }), titleVisibility: .visible) {
                Button("Delete", role: .destructive) { delete(pendingDelete) }
                Button("Cancel", role: .cancel) { pendingDelete = [] }
            } message: { Text("This removes YTD Studio's copy only. Your original file in Files is not touched. Items in use are skipped.") }
            .confirmationDialog("Delete every imported mod, staged file and export stored in the app?", isPresented: $confirmAll, titleVisibility: .visible) {
                Button("Delete all mod data", role: .destructive) { delete(report.items.filter { $0.kind != .temporary }) }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Exports you have not saved to Files will be lost. Items in use are skipped. Optimisation history (small records) is kept.") }
            .sheet(item: $details) { StorageDetailView(item: $0) }
            .sheet(isPresented: $reviewTemporary) { TemporaryReviewView(items: report.items(.temporary)) { refresh() } }
            .sheet(item: $exportJob, onDismiss: { if let u = standIn { ExportPipeline.discardStandIn(u); standIn = nil } }) { job in exportSheet(job) }
            .sheet(isPresented: $showDiagnostics) { DiagnosticsView() }
            .fullScreenCover(isPresented: Binding(get: { reoptimize != nil }, set: { if !$0 { reoptimize = nil; refresh() } })) {
                ModAnalyzerView(initialSource: reoptimize)
            }
            .alert("Storage", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) { message = nil }
            } message: { Text(message ?? "") }
        }
    }

    // MARK: Lists

    private func visible(_ kind: StorageItem.Kind) -> [StorageItem] {
        var items = report.items(kind)
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        if !q.isEmpty { items = items.filter { $0.name.lowercased().contains(q) || $0.fileType.lowercased().contains(q) } }
        switch sort {
        case .size: items.sort { $0.bytes > $1.bytes }
        case .date: items.sort { $0.modified > $1.modified }
        case .name: items.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        }
        return items
    }

    private var deleteTitle: String {
        if pendingDelete.count == 1, let i = pendingDelete.first { return "Delete \(i.name) (\(fileSize(i.bytes)))?" }
        return "Delete \(pendingDelete.count) items (\(fileSize(pendingDelete.reduce(0) { $0 + $1.bytes })))?"
    }

    private func figure(_ label: String, _ v: Int64?) -> some View {
        LabeledContent(label, value: v.map(fileSize) ?? (scanned ? "None" : "Not measured"))
    }

    private var totalsSection: some View {
        Section {
            figure("Used by YTD Studio", scanned ? report.totalBytes : nil)
            figure("Stored mods", scanned ? report.bytes(.importedMod) : nil)
            figure("Staged files", scanned ? report.bytes(.staged) : nil)
            figure("Temporary processing files", scanned ? report.bytes(.temporary) : nil)
            figure("Exported files", scanned ? report.bytes(.export) : nil)
            LabeledContent("Available on this iPhone", value: report.availableBytes.map(fileSize) ?? "Not measured")
            if let resident = StudioMemory.currentResidentBytes {
                LabeledContent("YTD Studio current RAM", value: fileSize(Int64(resident)))
                LabeledContent("Sampled peak RAM", value: fileSize(Int64(StudioMemory.sampledPeakResidentBytes)))
            }
            if let headroom = StudioMemory.availableProcessBytes {
                LabeledContent("YTD Studio process headroom", value: fileSize(Int64(headroom)))
                LabeledContent("Adaptive safety reserve", value: fileSize(Int64(StudioMemory.safetyReserveBytes)))
                LabeledContent("Memory pressure", value: StudioMemory.pressureDescription)
            } else {
                LabeledContent("YTD Studio process headroom", value: "Not measured")
            }
            if scanning { HStack { ProgressView(); Text("Measuring…").font(.caption) } }
            Button { showDiagnostics = true } label: { Label("Memory & diagnostics", systemImage: "waveform.path.ecg") }
        } header: { Text("Storage") } footer: {
            Text("Sizes are measured from the files on disk (allocated size), without opening them. \"Available\" is what iOS reports for important data.")
        }
    }

    private var policySection: some View {
        Section {
            Picker("Keep mods", selection: $policyRaw) {
                ForEach(StoragePolicy.allCases) { Text($0.title).tag($0.rawValue) }
            }
            Text((StoragePolicy(rawValue: policyRaw) ?? .temporaryOnly).explanation).font(.caption).foregroundStyle(.secondary)
        } header: { Text("Storage preference") }
    }

    private func kindSection(_ kind: StorageItem.Kind, _ items: [StorageItem]) -> some View {
        Section {
            ForEach(items) { item in
                HStack(alignment: .top, spacing: 10) {
                    if selecting {
                        Button { toggle(item) } label: {
                            Image(systemName: selected.contains(item.id) ? "checkmark.circle.fill" : "circle").font(.title3)
                        }.buttonStyle(.plain).disabled(item.inUse)
                    }
                    StorageCard(item: item, duplicateOf: duplicates[item.id], wide: sizeClass == .regular, showActions: !selecting,
                                canReoptimise: kind == .importedMod || kind == .staged || kind == .export,
                                onDelete: { pendingDelete = [item] }, onExport: { export(item) },
                                onDetails: { details = item }, onReoptimise: { reoptimize = optimisable(item) })
                }
                .padding(.vertical, 4)
            }
        } header: { Text("\(kind.rawValue) (\(items.count))") }
    }

    private var cleanupSection: some View {
        Section {
            Button { reviewTemporary = true } label: { Label("Review & delete temporary files", systemImage: "trash.slash") }
            Button(role: .destructive) { confirmAll = true } label: { Label("Delete all imported mods and exports", systemImage: "trash") }
        } header: { Text("Clean up") } footer: {
            Text("Temporary data is also removed automatically after each job and at the next launch after a crash. Exports are never deleted automatically before you save them, and nothing in use is deleted.")
        }
    }

    private func exportSheet(_ job: ExportJob) -> some View {
        NavigationStack {
            List {
                if let u = job.url {
                    LabeledContent("File", value: u.lastPathComponent)
                    LabeledContent("Size", value: fileSize(StudioFiles.size(u)))
                    SaveToFilesButton(title: "Save to Files", filename: u.lastPathComponent, source: .file(u),
                                      onSaved: { job.deleteAfterSave ? StudioStorage.exportSaved($0, policy: .current()) : false })
                    ShareLink(item: u) { Label("Share…", systemImage: "square.and.arrow.up") }
                } else if let e = job.error {
                    Label(e, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.footnote)
                } else {
                    HStack { ProgressView(); Text(job.progress.isEmpty ? "Preparing…" : job.progress).font(.footnote) }
                }
            }
            .navigationTitle(job.title).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { exportJob = nil; refresh() } } }
        }
    }

    // MARK: Actions

    private func toggle(_ item: StorageItem) {
        if selected.contains(item.id) { selected.remove(item.id) } else { selected.insert(item.id) }
    }

    private func refresh() {
        guard !scanning else { return }   // repeated taps never start overlapping scans
        scanning = true
        Task.detached(priority: .userInitiated) {
            let r = StudioStorage.scan()
            await MainActor.run { report = r; scanning = false; scanned = true; selected = selected.filter { id in r.items.contains { $0.id == id } } }
            var map: [String: String] = [:]
            for g in StudioStorage.possibleDuplicates(r.items) {
                for i in g { map[i.id] = g.first { $0.id != i.id }?.name }
            }
            await MainActor.run { duplicates = map }
        }
    }

    private func delete(_ items: [StorageItem]) {
        pendingDelete = []; selected.removeAll()
        Task.detached(priority: .userInitiated) {
            var freed: Int64 = 0, skipped: [String] = []
            for i in items {
                do { freed += try StudioStorage.delete(i) } catch { skipped.append("\(i.name): \(error.localizedDescription)") }
            }
            StudioDiagnostics.shared.record(.cleanup, detail: "storage manager deleted \(items.count - skipped.count) item(s)", bytes: freed)
            let text = "Deleted \(items.count - skipped.count) item(s): \(fileSize(freed)) freed." + (skipped.isEmpty ? "" : "\nKept: " + skipped.joined(separator: "\n"))
            await MainActor.run { message = text; refresh() }
        }
    }

    /// A single file is exported as it is (no copy); a folder is zipped in the background (streamed, verified).
    private func export(_ item: StorageItem) {
        if let f = item.primaryFile { exportJob = ExportJob(title: item.name, url: f, standIn: false, deleteAfterSave: item.kind == .export); return }
        zipAndExport([item], title: item.name, name: item.name.replacingOccurrences(of: "/", with: "_") + ".zip")
    }

    private func exportSelected() {
        let items = report.items.filter { selected.contains($0.id) }
        if items.count == 1, let f = items[0].primaryFile { exportJob = ExportJob(title: items[0].name, url: f, standIn: false, deleteAfterSave: items[0].kind == .export); return }
        zipAndExport(items, title: "\(items.count) items", name: "YTDStudio-Selection.zip")
    }

    private func zipAndExport(_ items: [StorageItem], title: String, name: String) {
        let job = ExportJob(title: title, url: nil, standIn: true)
        exportJob = job
        let jobID = job.id
        Task.detached(priority: .userInitiated) {
            do {
                let dir = try StudioFiles.makeWorkDirectory("YTDStudio-Export")
                let zip = try ExportPipeline.zipItems(items.map(\.url), into: dir, name: name) { done, total in
                    Task { @MainActor in if exportJob?.id == jobID { exportJob?.progress = "Zipping \(done) of \(total) files" } }
                }
                ActiveWorkRegistry.shared.remove(dir)
                await MainActor.run { if exportJob?.id == jobID { exportJob?.url = zip; standIn = zip } else { ExportPipeline.discardStandIn(zip) } }
            } catch {
                await MainActor.run { if exportJob?.id == jobID { exportJob?.error = error.localizedDescription } }
            }
        }
    }

    private func optimisable(_ item: StorageItem) -> URL {
        item.kind != .importedMod ? (item.primaryFile ?? item.url) : item.url
    }
}

/// One stored item: readable name and size, date, type and category, status, and an action area that stays
/// readable on a narrow iPhone (2 × 2 grid; one row of four on wide screens). Labels never wrap per character.
struct StorageCard: View {
    let item: StorageItem
    var duplicateOf: String?
    var wide = false
    var showActions = true
    var canReoptimise = true
    var onDelete: () -> Void = {}
    var onExport: () -> Void = {}
    var onDetails: () -> Void = {}
    var onReoptimise: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(2).truncationMode(.middle)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(fileSize(item.bytes)).font(.subheadline.monospacedDigit()).fixedSize()
            }
            Text("\(item.fileType) • \(item.fileCount) file(s) • \(item.modified.formatted(date: .abbreviated, time: .shortened))")
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
            HStack(spacing: 6) {
                badge(item.kind.rawValue, .gray)
                if item.inUse { badge("In use", .orange) }
                if let duplicateOf { badge("Possible duplicate of \(duplicateOf)", .yellow) }
            }
            if showActions {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: wide ? 4 : 2), spacing: 8) {
                    action("Delete", "trash", role: .destructive, disabled: item.inUse, onDelete)
                    action("Export", "square.and.arrow.up", onExport)
                    action("Details", "info.circle", onDetails)
                    if canReoptimise { action("Re-optimise", "bolt", disabled: item.inUse, onReoptimise) }
                }
            }
        }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.caption2.weight(.medium)).lineLimit(1).padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
    }

    private func action(_ title: String, _ icon: String, role: ButtonRole? = nil, disabled: Bool = false, _ run: @escaping () -> Void) -> some View {
        Button(role: role, action: run) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                Text(title).lineLimit(1).minimumScaleFactor(0.85)
            }
            .font(.subheadline.weight(.medium))
            .frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .disabled(disabled)
        .accessibilityLabel("\(title) \(item.name)")
    }
}

/// Reviews temporary data before deleting it: entries in use or changed in the last 2 minutes are kept.
private struct TemporaryReviewView: View {
    let items: [StorageItem]
    var onDone: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var chosen = Set<String>()
    @State private var result: String?

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty { Text("No temporary files.").font(.footnote) }
                ForEach(items) { i in
                    let recent = Date().timeIntervalSince(i.modified) < 120
                    Button { if chosen.contains(i.id) { chosen.remove(i.id) } else { chosen.insert(i.id) } } label: {
                        HStack {
                            Image(systemName: chosen.contains(i.id) ? "checkmark.circle.fill" : "circle")
                            VStack(alignment: .leading) {
                                Text(i.name).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle)
                                Text("\(fileSize(i.bytes)) • \(i.modified.formatted(date: .omitted, time: .shortened))\(i.inUse ? " • in use" : recent ? " • changed just now" : "")")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }.disabled(i.inUse || recent)
                }
                if let result { Text(result).font(.footnote) }
            }
            .navigationTitle("Temporary files").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss(); onDone() } }
                ToolbarItem(placement: .primaryAction) {
                    Menu("Select") {
                        Button("All that can be deleted") { chosen = Set(items.filter { !$0.inUse && Date().timeIntervalSince($0.modified) >= 120 }.map(\.id)) }
                        Button("None") { chosen.removeAll() }
                    }
                }
                ToolbarItem(placement: .bottomBar) {
                    Button(role: .destructive) { deleteChosen() } label: { Label("Delete \(chosen.count) item(s)", systemImage: "trash") }.disabled(chosen.isEmpty)
                }
            }
        }
    }

    private func deleteChosen() {
        var freed: Int64 = 0, n = 0
        for i in items where chosen.contains(i.id) { if let b = try? StudioStorage.delete(i) { freed += b; n += 1 } }
        StudioDiagnostics.shared.record(.cleanup, detail: "temporary review deleted \(n) item(s)", bytes: freed)
        result = "Deleted \(n) item(s), \(fileSize(freed)) freed."
        chosen.removeAll()
    }
}

private struct StorageDetailView: View {
    let item: StorageItem
    @Environment(\.dismiss) private var dismiss
    @State private var contents: [String]?
    var body: some View {
        NavigationStack {
            List {
                LabeledContent("Kind", value: item.kind.rawValue)
                LabeledContent("Type", value: item.fileType)
                LabeledContent("Size", value: fileSize(item.bytes))
                LabeledContent("Files", value: "\(item.fileCount)")
                LabeledContent("Last changed", value: item.modified.formatted(date: .abbreviated, time: .shortened))
                LabeledContent("In use", value: item.inUse ? "Yes" : "No")
                Section("Location in the app") { Text(item.url.path).font(.caption.monospaced()).textSelection(.enabled) }
                Section("Contents") {
                    if let contents { ForEach(contents, id: \.self) { Text($0).font(.caption.monospaced()) } }
                    else { ProgressView() }
                }
            }
            .navigationTitle(item.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                let url = item.url
                let list = await Task.detached(priority: .userInitiated) { () -> [String] in
                    guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return [url.lastPathComponent] }
                    var out: [String] = []
                    for case let f as URL in walker {
                        let size = (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                        out.append(f.path.replacingOccurrences(of: url.path + "/", with: "") + "  " + fileSize(Int64(size)))
                        if out.count >= 300 { out.append("…"); break }
                    }
                    return out.isEmpty ? [url.lastPathComponent] : out
                }.value
                contents = list
            }
        }
    }
}

// MARK: - Device compatibility

struct DeviceCompatibilityView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var device = DeviceProfile.current()
    @State private var applied: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Device", value: device.displayName)
                    LabeledContent("Model identifier", value: device.identifier)
                    LabeledContent("Memory (RAM)", value: String(format: "%.1f GB", device.ramGB))
                    if let a = device.availableProcessMemory { LabeledContent("Memory this app may still use", value: fileSize(Int64(a))) }
                    if let s = device.availableStorage { LabeledContent("Free storage", value: fileSize(s)) }
                    LabeledContent("Screen", value: screenText)
                    LabeledContent("CPU cores", value: "\(device.processorCount)")
                    LabeledContent("GPU", value: [device.gpuName, device.gpuFamily].compactMap { $0 }.joined(separator: " • "))
                    LabeledContent("Native BC/DXT textures", value: device.supportsBC.map { $0 ? "Yes" : "No — a port must convert them" } ?? "Unknown")
                    LabeledContent("Low Power Mode", value: device.lowPowerMode ? "On" : "Off")
                    LabeledContent("Thermal state", value: device.thermalState)
                    LabeledContent("iOS", value: device.systemVersion)
                } header: { Text("This device (read from the system)") } footer: {
                    Text("Total RAM is not memory available to GTA V: iOS, other apps and the game itself share it. Presets start from \(GraphicsBudget.mb(device.baseBudgetBytes)) per texture file (1/48 of RAM, or less when this app already has less memory left, clamped to 32–256 MB). That is a budget rule, not a measurement of the game.")
                }
                Section {
                    ForEach(device.presets()) { p in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(p.kind.rawValue + (p.kind == device.recommended ? "  (recommended)" : "")).font(.subheadline.weight(.bold))
                                Spacer()
                                Button("Use") { StudioProcessingSettings.apply(p); applied = p.kind.rawValue }.buttonStyle(.borderedProminent).font(.caption)
                            }
                            Text(p.summary).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Custom").font(.subheadline.weight(.bold))
                        Text("Set every value yourself in Advanced Controls. Presets only fill in the same settings.").font(.caption).foregroundStyle(.secondary)
                    }
                    if let applied { Label("\(applied) applied to Settings ▸ Processing", systemImage: "checkmark.circle").foregroundStyle(.green) }
                } header: { Text("Presets for this device") } footer: {
                    Text("Memory figures are exact arithmetic for texture data; how much the game then saves at runtime cannot be measured on this device.")
                }
            }
            .navigationTitle("Device Compatibility").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button { device = DeviceProfile.current() } label: { Image(systemName: "arrow.clockwise") } }
            }
        }
    }

    private var screenText: String {
        let s = UIScreen.main
        return "\(Int(s.nativeBounds.width))×\(Int(s.nativeBounds.height)) px @\(Int(s.nativeScale))x, up to \(s.maximumFramesPerSecond) Hz"
    }
}

// MARK: - Advanced controls

/// Undo/redo over the stored processing settings (snapshots of every key the engine reads).
@MainActor
final class SettingsHistory: ObservableObject {
    @Published private(set) var undoStack: [[String: Any]] = []
    @Published private(set) var redoStack: [[String: Any]] = []
    private var last: [String: Any] = SettingsHistory.snapshot()

    static func snapshot(_ d: UserDefaults = .standard) -> [String: Any] {
        var s: [String: Any] = [:]
        for k in StudioProcessingSettings.allKeys { if let v = d.object(forKey: k) { s[k] = v } }
        return s
    }
    private static func restore(_ s: [String: Any], _ d: UserDefaults = .standard) {
        for k in StudioProcessingSettings.allKeys { if let v = s[k] { d.set(v, forKey: k) } else { d.removeObject(forKey: k) } }
    }
    private static func same(_ a: [String: Any], _ b: [String: Any]) -> Bool { NSDictionary(dictionary: a).isEqual(to: b) }

    /// Call after a change has been committed (slider released, toggle flipped, preset applied).
    func commit() {
        let now = Self.snapshot()
        guard !Self.same(now, last) else { return }
        undoStack.append(last); redoStack.removeAll(); last = now
        if undoStack.count > 100 { undoStack.removeFirst() }
    }
    func undo() { guard let prev = undoStack.popLast() else { return }; redoStack.append(Self.snapshot()); Self.restore(prev); last = prev }
    func redo() { guard let next = redoStack.popLast() else { return }; undoStack.append(Self.snapshot()); Self.restore(next); last = next }
}

/// A continuous size slider on a logarithmic scale (it moves smoothly; nothing snaps unless asked).
private struct EdgeSlider: View {
    let title: String
    let key: String
    let allowOff: Bool
    let snap: Bool
    let range: ClosedRange<Double>
    let onCommit: () -> Void
    @AppStorage private var stored: Int
    @State private var position: Double = 11

    init(_ title: String, key: String, allowOff: Bool = true, snap: Bool, range: ClosedRange<Double> = 4...13, defaultValue: Int = 0, onCommit: @escaping () -> Void) {
        self.title = title; self.key = key; self.allowOff = allowOff; self.snap = snap; self.range = range; self.onCommit = onCommit
        _stored = AppStorage(wrappedValue: defaultValue, key)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline)
                Spacer()
                Text(stored >= 16 ? "\(stored) px" : "off").font(.subheadline.monospacedDigit()).foregroundStyle(stored >= 16 ? Color.primary : Color.secondary)
            }
            if allowOff {
                Toggle("Limit", isOn: Binding(get: { stored >= 16 }, set: { on in stored = on ? Int(pow(2, position).rounded()) : 0; onCommit() }))
                    .font(.caption)
            }
            if stored >= 16 || !allowOff {
                Slider(value: $position, in: range, onEditingChanged: { editing in
                    guard !editing else { return }
                    if snap { position = position.rounded(); stored = Int(pow(2, position)) }
                    onCommit()
                })
                .onChange(of: position) { v in stored = max(16, Int(pow(2, v).rounded())) }
                Text(effect).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .onAppear { if stored >= 16 { position = log2(Double(stored)) } }
    }

    /// What the limit really does: mip levels halve, so a texture lands on the largest halving step ≤ the limit.
    private var effect: String {
        func land(_ e: Int) -> Int { var x = e; while x > stored && x > 4 { x /= 2 }; return x }
        return "Result: 4096 → \(land(4096)), 2048 → \(land(2048)), 1024 → \(land(1024)) px (sizes halve per mip level)"
    }
}

struct AdvancedControlsView: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var history = SettingsHistory()
    @AppStorage("processing.sliderSnap") private var snap = false
    @AppStorage(StudioProcessingSettings.scalePercentKey) private var percent: Double = 0
    @AppStorage(StudioProcessingSettings.preserveNormalsKey) private var keepNormals = false
    @AppStorage(StudioProcessingSettings.preserveSpecularKey) private var keepSpecular = false
    @State private var refreshID = UUID()
    @State private var preview: ModAnalysisReport?
    @State private var previewSource: URL?
    @State private var busy = false
    @State private var status = ""
    @State private var cancel = CancelFlag()
    @State private var fileOverrides: [String: Int] = [:]
    @State private var textureOverrides: [String: [String: Int]] = [:]
    @State private var result: UniversalModEngine.OptimizeResult?
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            List {
                controlsSection.id(refreshID)
                rolesSection.id(refreshID)
                categoriesSection.id(refreshID)
                previewSection
                if let preview { ForEach(preview.files.filter { !$0.texturePlan.isEmpty }) { fileSection($0) } }
                if let result { resultSection(result) }
            }
            .navigationTitle("Advanced Controls").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { cancel.set(); dismiss() } }
                ToolbarItemGroup(placement: .primaryAction) {
                    Button { history.undo(); refreshID = UUID() } label: { Image(systemName: "arrow.uturn.backward") }.disabled(history.undoStack.isEmpty).accessibilityLabel("Undo")
                    Button { history.redo(); refreshID = UUID() } label: { Image(systemName: "arrow.uturn.forward") }.disabled(history.redoStack.isEmpty).accessibilityLabel("Redo")
                }
            }
            .alert("Advanced Controls", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) { errorText = nil }
            } message: { Text(errorText ?? "") }
        }
    }

    private var controlsSection: some View {
        Section {
            Toggle("Snap sliders to powers of two when released", isOn: $snap)
            EdgeSlider("Maximum texture size", key: StudioProcessingSettings.customEdgeKey, snap: snap, range: 6...13, onCommit: history.commit)
            EdgeSlider("Never reduce below", key: StudioProcessingSettings.minEdgeKey, allowOff: false, snap: snap, range: 4...9, defaultValue: 64, onCommit: history.commit)
            VStack(alignment: .leading, spacing: 4) {
                HStack { Text("Scale every texture"); Spacer(); Text(percent > 0 && percent < 100 ? String(format: "%.0f %%", percent) : "100 % (off)").monospacedDigit() }
                Slider(value: Binding(get: { percent > 0 ? percent : 100 }, set: { percent = $0 >= 99.5 ? 0 : $0 }), in: 5...100,
                       onEditingChanged: { if !$0 { if snap && percent > 0 { percent = [50.0, 25, 12.5, 6.25].min { abs($0 - percent) < abs($1 - percent) } ?? percent }; history.commit() } })
                Text(percentEffect).font(.caption2).foregroundStyle(.secondary)
            }
            Button("Reset to this device's recommended settings") {
                let d = DeviceProfile.current()
                StudioProcessingSettings.apply(DevicePreset(kind: d.recommended, device: d)); history.commit(); refreshID = UUID()
            }
        } header: { Text("Global") } footer: {
            Text("Every control writes the same settings the optimiser reads (Settings ▸ Processing shows them too). Custom maximum overrides the size picker there.")
        }
    }

    private var percentEffect: String {
        guard percent > 0 && percent < 100 else { return "Textures keep their own size (other limits still apply)." }
        func land(_ e: Int) -> Int { let target = Double(e) * percent / 100; var x = e; while Double(x) > target && x > 4 { x /= 2 }; return x }
        return "Result: 2048 → \(land(2048)), 1024 → \(land(1024)) px. Mip levels halve, so the size lands on the halving step at or below the target."
    }

    private var rolesSection: some View {
        Section {
            EdgeSlider("Diffuse / colour textures", key: StudioProcessingSettings.diffuseEdgeKey, snap: snap, onCommit: history.commit)
            EdgeSlider("Normal maps (BC5, *_n)", key: StudioProcessingSettings.normalEdgeKey, snap: snap, onCommit: history.commit)
            EdgeSlider("Specular maps (*_s)", key: StudioProcessingSettings.specularEdgeKey, snap: snap, onCommit: history.commit)
            EdgeSlider("Decals (names containing \"decal\")", key: StudioProcessingSettings.decalEdgeKey, snap: snap, onCommit: history.commit)
            Toggle("Keep normal maps at full size", isOn: $keepNormals).onChange(of: keepNormals) { _ in history.commit() }
            Toggle("Keep specular maps at full size", isOn: $keepSpecular).onChange(of: keepSpecular) { _ in history.commit() }
        } header: { Text("By texture role") } footer: {
            Text("Environment (cube/volume) maps are always kept: they cannot be reduced by dropping mip levels. Roles come from the format and name suffix.")
        }
    }

    private var categoriesSection: some View {
        Section {
            ForEach(TextureUseCategory.allCases) { c in
                EdgeSlider(c.rawValue, key: StudioProcessingSettings.categoryKey(c), snap: snap, onCommit: history.commit)
            }
        } header: { Text("By mod category (blood, vehicles, characters, world, effects…)") } footer: {
            Text("Categories come from folder and file names inside the mod.")
        }
    }

    // MARK: Preview and per-file / per-texture overrides

    private var previewSection: some View {
        Section {
            Button { pick() } label: { Label(previewSource == nil ? "Preview on a mod…" : "Preview another mod…", systemImage: "eye") }.disabled(busy)
            if let previewSource { Text(previewSource.lastPathComponent).font(.caption.monospaced()) }
            if busy { HStack { ProgressView(); Text(status).font(.caption) } }
            if let p = preview {
                LabeledContent("Texture memory (estimate)", value: "\(GraphicsBudget.mb(p.gpuBytes)) → \(GraphicsBudget.mb(p.gpuBytesAfter))")
                LabeledContent("Memory the game allocates", value: "\(GraphicsBudget.mb(p.declaredBytes)) → \(GraphicsBudget.mb(p.declaredBytesAfter))")
                LabeledContent("Textures that change", value: "\(p.reducibleTextures)")
                Button("Update preview with current settings") { analyze() }.disabled(busy)
                Button { optimize() } label: { Label("Optimise with these settings and overrides", systemImage: "bolt.fill") }.buttonStyle(.borderedProminent).disabled(busy)
            }
        } header: { Text("Preview") } footer: {
            Text("The preview runs the optimiser's own planning on the mod: nothing is written. Per-file and per-texture choices below are used by the Optimise button here.")
        }
    }

    private func fileSection(_ f: ModFileReport) -> some View {
        Section {
            Picker("This file", selection: Binding(get: { fileOverrides[f.path] ?? -1 }, set: { fileOverrides[f.path] = $0 < 0 ? nil : $0 })) {
                Text("Use the settings above").tag(-1)
                Text("Keep unchanged").tag(0)
                ForEach([4096, 2048, 1024, 512, 256, 128], id: \.self) { Text("Limit \($0) px").tag($0) }
            }
            ForEach(f.texturePlan) { t in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(t.name).font(.caption.weight(.semibold)).lineLimit(1)
                        Spacer()
                        Picker("", selection: Binding(get: { textureOverrides[f.path]?[t.name.lowercased()] ?? -1 },
                                                      set: { v in var m = textureOverrides[f.path] ?? [:]; m[t.name.lowercased()] = v < 0 ? nil : v; textureOverrides[f.path] = m })) {
                            Text("Auto").tag(-1)
                            Text("Keep").tag(0)
                            ForEach([2048, 1024, 512, 256, 128, 64], id: \.self) { Text("\($0)").tag($0) }
                        }.labelsHidden().pickerStyle(.menu)
                    }
                    Text("\(t.width)×\(t.height) \(t.format), \(t.mips) mips, \(GraphicsBudget.mb(t.bytes)) → " + (t.keptBecause.isEmpty ? "\(t.newWidth)×\(t.newHeight), \(GraphicsBudget.mb(t.newBytes))" : "kept (\(t.keptBecause))"))
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        } header: { Text(f.path).lineLimit(2) } footer: {
            Text("\(GraphicsBudget.mb(f.gpuBytes)) → \(GraphicsBudget.mb(f.gpuBytesAfter)) estimated; overrides take effect when you optimise from here (update the preview to see them).")
        }
    }

    private func resultSection(_ r: UniversalModEngine.OptimizeResult) -> some View {
        Section {
            LabeledContent("Mod size", value: "\(fileSize(r.inputBytes)) → \(fileSize(r.outputBytes))")
            LabeledContent("Texture memory (estimate)", value: "\(GraphicsBudget.mb(r.gpuBytesBefore)) → \(GraphicsBudget.mb(r.gpuBytesAfter))")
            if r.declaredBefore > 0 { LabeledContent("Memory the game allocates", value: "\(GraphicsBudget.mb(r.declaredBefore)) → \(GraphicsBudget.mb(r.declaredAfter))") }
            LabeledContent("Textures changed", value: "\(r.texturesReduced) of \(r.texturesSeen)")
            if let i = r.integrity { Text(i.summary).font(.caption).foregroundStyle(i.passed ? Color.green : Color.red) }
            if let out = r.outputURL {
                SaveToFilesButton(title: "Save optimised mod to Files", filename: out.lastPathComponent, source: .file(out), onSaved: { StudioStorage.exportSaved($0, policy: .current()) })
            } else {
                Text(r.log.last ?? "Nothing was exported.").font(.caption)
            }
        } header: { Text("Result") }
    }

    private func options() -> UniversalModEngine.Options {
        var o = StudioProcessingSettings.options()
        o.fileMaxEdge = fileOverrides
        o.textureOverrides = textureOverrides
        return o
    }

    private func pick() {
        ModDocumentPicker.present(folder: false, multiple: false) { urls in
            guard let picked = urls.first else { return }
            if let old = previewSource { StudioStorage.release(importedCopy: old, policy: .current(), keepAnswer: false) }
            busy = true; status = "Copying into app storage…"; preview = nil; result = nil; fileOverrides = [:]; textureOverrides = [:]
            Task.detached(priority: .userInitiated) {
                do {
                    let staged = try ImportStager.stage(picked)
                    await MainActor.run { previewSource = staged; analyze() }
                } catch {
                    await MainActor.run { busy = false; errorText = error.localizedDescription }
                }
            }
        }
    }

    private func analyze() {
        guard let src = previewSource else { return }
        let o = options(), flag = CancelFlag(); cancel = flag
        busy = true; status = "Planning…"
        Task.detached(priority: .userInitiated) {
            do {
                let r = try UniversalModEngine.analyze(src, options: o, cancel: flag) { s in Task { @MainActor in status = s } }
                await MainActor.run { preview = r; busy = false }
            } catch { await MainActor.run { busy = false; errorText = error.localizedDescription } }
        }
    }

    private func optimize() {
        guard let src = previewSource else { return }
        var o = options()
        let flag = CancelFlag(); cancel = flag
        busy = true; status = ProcessingStage.inspecting.label
        o.onStage = { st in Task { @MainActor in status = st.label } }
        Task.detached(priority: .userInitiated) {
            do {
                let out = try StudioStorage.makeExportDirectory()
                let r = try UniversalModEngine.optimize(src, outputDirectory: out, options: o, cancel: flag)
                await MainActor.run { result = r; busy = false }
            } catch { await MainActor.run { busy = false; errorText = flag.isSet ? "Cancelled; your original is unchanged." : error.localizedDescription } }
        }
    }
}
