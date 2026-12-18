import SwiftUI
import UIKit

private func fileSize(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }

// MARK: - Mod Storage Manager

struct StorageManagerView: View {
    @Environment(\.dismiss) private var dismiss
    @AppStorage(StoragePolicy.key) private var policyRaw = StoragePolicy.temporaryOnly.rawValue
    @State private var report = StorageReport()
    @State private var scanning = false
    @State private var pendingDelete: StorageItem?
    @State private var confirmTemporary = false
    @State private var confirmAll = false
    @State private var details: StorageItem?
    @State private var reoptimize: URL?
    @State private var message: String?
    @State private var exportURL: URL?
    @State private var exportFor: String?

    var body: some View {
        NavigationStack {
            List {
                totalsSection
                policySection
                ForEach(StorageItem.Kind.allCases, id: \.self) { kind in
                    let items = report.items(kind)
                    if !items.isEmpty { kindSection(kind, items) }
                }
                cleanupSection
            }
            .navigationTitle("Mod Storage Manager")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { Button { refresh() } label: { Image(systemName: "arrow.clockwise") }.disabled(scanning) }
            }
            .onAppear { refresh() }
            .confirmationDialog(deleteTitle, isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), titleVisibility: .visible) {
                Button("Delete", role: .destructive) { if let i = pendingDelete { delete(i) } }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            } message: { Text("This removes YTD Studio's copy only. Your original file in Files is not touched.") }
            .confirmationDialog("Delete all temporary processing data?", isPresented: $confirmTemporary, titleVisibility: .visible) {
                Button("Delete temporary data", role: .destructive) { cleanTemporary() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Folders a running job is using, and anything changed in the last 2 minutes, are kept.") }
            .confirmationDialog("Delete every imported mod, staged file and export stored in the app?", isPresented: $confirmAll, titleVisibility: .visible) {
                Button("Delete all mod data", role: .destructive) { deleteAllMods() }
                Button("Cancel", role: .cancel) {}
            } message: { Text("Exports you have not saved to Files will be lost. Optimisation history (small records) is kept.") }
            .sheet(item: $details) { StorageDetailView(item: $0) }
            .fullScreenCover(isPresented: Binding(get: { reoptimize != nil }, set: { if !$0 { reoptimize = nil; refresh() } })) {
                ModAnalyzerView(initialSource: reoptimize)
            }
            .alert("Storage", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("OK", role: .cancel) { message = nil }
            } message: { Text(message ?? "") }
        }
    }

    private var deleteTitle: String {
        guard let i = pendingDelete else { return "" }
        return "Delete \(i.name) (\(fileSize(i.bytes)))?"
    }

    private var totalsSection: some View {
        Section {
            LabeledContent("Used by YTD Studio", value: fileSize(report.totalBytes))
            if let resident = StudioMemory.currentResidentBytes {
                LabeledContent("YTD Studio current RAM", value: fileSize(Int64(resident)))
                LabeledContent("Sampled peak RAM", value: fileSize(Int64(StudioMemory.sampledPeakResidentBytes)))
            }
            if let headroom = StudioMemory.availableProcessBytes {
                LabeledContent("YTD Studio process headroom", value: fileSize(Int64(headroom)))
                LabeledContent("Adaptive safety reserve", value: fileSize(Int64(StudioMemory.safetyReserveBytes)))
                LabeledContent("Memory pressure", value: StudioMemory.pressureDescription)
            } else {
                LabeledContent("YTD Studio process headroom", value: "Not available")
            }
            ForEach(StorageItem.Kind.allCases, id: \.self) { k in
                if report.bytes(k) > 0 { LabeledContent(k.rawValue, value: fileSize(report.bytes(k))) }
            }
            if let free = report.availableBytes { LabeledContent("Available on this iPhone", value: fileSize(free)) }
            if scanning { ProgressView() }
        } header: { Text("Storage") } footer: {
            Text("Sizes are measured from the files on disk (allocated size). \"Available\" is what iOS reports for important data.")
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
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(item.name).font(.subheadline.weight(.semibold)).lineLimit(2)
                        Spacer()
                        Text(fileSize(item.bytes)).font(.subheadline.monospacedDigit())
                    }
                    Text("\(item.fileCount) file(s) • \(item.modified.formatted(date: .abbreviated, time: .shortened))").font(.caption).foregroundStyle(.secondary)
                    // A two-column grid prevents SwiftUI from compressing four actions
                    // into narrow horizontal controls on iPhone-sized sheets.
                    LazyVGrid(columns: [GridItem(.flexible(minimum: 120), spacing: 8),
                                        GridItem(.flexible(minimum: 120), spacing: 8)],
                              alignment: .leading, spacing: 8) {
                        Button(role: .destructive) { pendingDelete = item } label: {
                            Label("Delete", systemImage: "trash")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .lineLimit(1).minimumScaleFactor(0.85)
                        }
                        .accessibilityLabel(kind == .importedMod ? "Delete imported mod" : "Delete")
                        Button { prepareExport(item) } label: {
                            Label("Export", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .lineLimit(1).minimumScaleFactor(0.85)
                        }
                        Button { details = item } label: {
                            Label("Details", systemImage: "info.circle")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .lineLimit(1).minimumScaleFactor(0.85)
                        }
                        if kind == .importedMod || kind == .staged || kind == .export {
                            Button { reoptimize = optimisable(item) } label: {
                                Label("Re-optimise", systemImage: "bolt")
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .lineLimit(1).minimumScaleFactor(0.85)
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    if let exportURL, exportFor == item.id {
                        SaveToFilesButton(title: "Save \(exportURL.lastPathComponent) to Files", filename: exportURL.lastPathComponent, source: .file(exportURL))
                    }
                }
            }
        } header: { Text(kind.rawValue) }
    }

    private var cleanupSection: some View {
        Section {
            Button(role: .destructive) { confirmTemporary = true } label: { Label("Delete all temporary data", systemImage: "trash.slash") }
            Button(role: .destructive) { confirmAll = true } label: { Label("Delete all imported mods and exports", systemImage: "trash") }
        } header: { Text("Clean up") } footer: {
            Text("Temporary data is also removed automatically after each job and at the next launch after a crash. Exports are never deleted automatically before you save them.")
        }
    }

    // MARK: Actions

    private func refresh() {
        scanning = true
        Task.detached(priority: .userInitiated) {
            let r = StudioStorage.scan()
            await MainActor.run { report = r; scanning = false }
        }
    }

    private func delete(_ item: StorageItem) {
        pendingDelete = nil
        do { let freed = try StudioStorage.delete(item); message = "Deleted \(item.name): \(fileSize(freed)) freed." }
        catch { message = error.localizedDescription }
        refresh()
    }

    private func cleanTemporary() {
        let r = StudioStorage.deleteTemporary(minimumAge: 120)
        message = "Removed \(r.count) temporary item(s), \(fileSize(r.bytes))."
        refresh()
    }

    private func deleteAllMods() {
        var freed: Int64 = 0
        for i in report.items where i.kind != .temporary { freed += (try? StudioStorage.delete(i)) ?? 0 }
        message = "Deleted stored mods and exports: \(fileSize(freed)) freed."
        refresh()
    }

    /// A single file is exported as it is; a folder is zipped first (verified by ModExportBuilder).
    private func prepareExport(_ item: StorageItem) {
        exportFor = item.id
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: item.url.path, isDirectory: &isDir)
        if !isDir.boolValue { exportURL = item.url; return }
        let files = (try? FileManager.default.contentsOfDirectory(at: item.url, includingPropertiesForKeys: nil)) ?? []
        if files.count == 1, let only = files.first, !((try? only.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false) { exportURL = only; return }
        do { exportURL = try ModExportBuilder.build(from: item.url, tag: String(UUID().uuidString.prefix(6))) }
        catch { message = error.localizedDescription }
    }

    private func optimisable(_ item: StorageItem) -> URL {
        let files = (try? FileManager.default.contentsOfDirectory(at: item.url, includingPropertiesForKeys: nil)) ?? []
        return files.count == 1 && item.kind != .importedMod ? files[0] : item.url
    }
}

private struct StorageDetailView: View {
    let item: StorageItem
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                LabeledContent("Kind", value: item.kind.rawValue)
                LabeledContent("Size", value: fileSize(item.bytes))
                LabeledContent("Files", value: "\(item.fileCount)")
                LabeledContent("Last changed", value: item.modified.formatted(date: .abbreviated, time: .shortened))
                Section("Location in the app") { Text(item.url.path).font(.caption.monospaced()).textSelection(.enabled) }
                Section("Contents") {
                    ForEach(contents, id: \.self) { Text($0).font(.caption.monospaced()) }
                }
            }
            .navigationTitle(item.name).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
    private var contents: [String] {
        guard let walker = FileManager.default.enumerator(at: item.url, includingPropertiesForKeys: [.fileSizeKey]) else { return [item.url.lastPathComponent] }
        var out: [String] = []
        for case let f as URL in walker {
            let size = (try? f.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            out.append(f.path.replacingOccurrences(of: item.url.path + "/", with: "") + "  " + fileSize(Int64(size)))
            if out.count >= 300 { out.append("…"); break }
        }
        return out.isEmpty ? [item.url.lastPathComponent] : out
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
