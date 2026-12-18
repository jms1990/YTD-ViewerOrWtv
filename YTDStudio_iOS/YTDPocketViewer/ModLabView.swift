import SwiftUI

/// Mod Lab: Blood FX Studio, Repair Center, Compatibility Center, Dependency Explorer and format support,
/// all driven by ModIntelligence (static analysis) and, for repairs, by UniversalModEngine + ModIntegrity
/// (verified export to a new file; the imported original is never modified).
struct ModLabView: View {
    enum LabSection: String, CaseIterable, Identifiable {
        case blood = "Blood FX", repair = "Repair", compat = "Compatibility", deps = "Dependencies", formats = "Formats"
        var id: String { rawValue }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var sources: [URL] = []
    @State private var report: ModIntelligenceReport?
    @State private var section: LabSection = .blood
    @State private var busy = false
    @State private var status = ""
    @State private var cancel = CancelFlag()
    @State private var errorText: String?
    @State private var reportFile: URL?
    @State private var repairResult: UniversalModEngine.OptimizeResult?
    @State private var repairTarget = ""
    @State private var showInspector = false

    var body: some View {
        NavigationStack {
            List {
                sourceSection
                if busy { busySection }
                if let report {
                    summarySection(report)
                    Picker("Section", selection: $section) {
                        ForEach(LabSection.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                    sectionContent(report)
                } else if !busy {
                    formatsSection
                }
                if let repairResult { repairResultSection(repairResult) }
            }
            .navigationTitle("Mod Lab")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { cancel.set(); releaseSources(); dismiss() } } }
            .sheet(isPresented: $showInspector) { BloodInspectorView(sources: sources) }
            .alert("Mod Lab", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) { errorText = nil }
            } message: { Text(errorText ?? "") }
        }
    }

    // MARK: Sections

    private var sourceSection: some View {
        SwiftUI.Section {
            Button { pick() } label: { Label("Import one or more mods (ZIP, OIV, RPF, YTD…)", systemImage: "square.and.arrow.down.on.square") }
                .disabled(busy)
            ForEach(sources, id: \.self) { Text($0.lastPathComponent).font(.footnote.monospaced()) }
            if !sources.isEmpty {
                Button("Analyse again") { analyze() }.disabled(busy)
                Button { showInspector = true } label: { Label("Blood Effect Dependency Inspector", systemImage: "drop.triangle") }.disabled(busy)
            }
        } header: { Text("Mods") } footer: {
            Text("Import several mods together to check them against each other (for example two blood mods). Every check is a static check of the files: nothing is executed and nothing is tested in the game.")
        }
    }

    private var busySection: some View {
        SwiftUI.Section {
            HStack { ProgressView(); Text(status).font(.footnote).lineLimit(2) }
            Button("Cancel", role: .destructive) { cancel.set() }
        }
    }

    private func summarySection(_ r: ModIntelligenceReport) -> some View {
        SwiftUI.Section {
            Text("\(r.fileCount) files • \(r.textureCount) textures • declared graphics memory \(GraphicsBudget.mb(r.declaredGraphics))").font(.footnote)
            Text("\(r.errors) error(s) • \(r.warnings) warning(s) • \(r.conflicts.count) conflict(s) • \(r.edges.count) dependency link(s)").font(.footnote)
            Text(categoryLine(r)).font(.caption).foregroundStyle(.secondary)
            if let reportFile { ShareLink(item: reportFile) { Label("Share full report", systemImage: "doc.text") } }
        } header: { Text("Overview") }
    }

    @ViewBuilder private func sectionContent(_ r: ModIntelligenceReport) -> some View {
        switch section {
        case .blood: bloodSection(r)
        case .repair: repairSection(r)
        case .compat: compatSection(r)
        case .deps: depsSection(r)
        case .formats: formatsSection
        }
    }

    private func bloodSection(_ r: ModIntelligenceReport) -> some View {
        SwiftUI.Section {
            if r.bloodFX.isEmpty {
                Text("No blood, decal or blood-effect data found in these mods.").font(.footnote)
            }
            ForEach(r.bloodFX) { c in
                VStack(alignment: .leading, spacing: 3) {
                    Label(c.name, systemImage: icon(c.status)).foregroundStyle(color(c.status)).font(.subheadline.weight(.semibold))
                    Text(c.detail).font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: { Text("Blood FX validation") } footer: {
            Text(r.bloodFX.isEmpty ? "" : (r.bloodFXPassed ? "Static checks passed. Test in a copy of your game: this device cannot run GTA V." : "At least one check failed. Fix it in Repair before installing; an import that opens is not a working mod."))
        }
    }

    private func repairSection(_ r: ModIntelligenceReport) -> some View {
        SwiftUI.Section {
            if r.diagnostics.isEmpty { Text("No problems found.").font(.footnote) }
            ForEach(r.diagnostics) { d in DiagnosticRow(d: d) { action in runRepair(action, mod: d.mod) } }
        } header: { Text("Repair Center") } footer: {
            Text("Each repair writes a NEW file, reopens it and verifies it against the original (names, formats, transparency, references, install operations). If verification fails nothing is exported. Problems marked \"needs you\" cannot be fixed safely on this device.")
        }
    }

    private func compatSection(_ r: ModIntelligenceReport) -> some View {
        SwiftUI.Section {
            if r.mods.count < 2 { Text("Import two or more mods to compare them.").font(.footnote) }
            else if r.conflicts.isEmpty { Text("No two mods replace the same game file with different contents.").font(.footnote) }
            ForEach(r.conflicts) { c in
                VStack(alignment: .leading, spacing: 3) {
                    Label(c.gameFile, systemImage: c.bloodChain ? "drop.triangle" : "arrow.triangle.merge").font(.subheadline.weight(.semibold))
                        .foregroundStyle(c.bloodChain ? Color.orange : Color.primary)
                    ForEach(c.sources, id: \.self) { Text($0).font(.caption.monospaced()).foregroundStyle(.secondary) }
                }
            }
        } header: { Text("Compatibility Center") } footer: {
            Text("A conflict is the same game file name shipped by several mods with different contents: only the one installed last is used.")
        }
    }

    private func depsSection(_ r: ModIntelligenceReport) -> some View {
        SwiftUI.Section {
            if r.edges.isEmpty { Text("No name-level links found.").font(.footnote) }
            ForEach(r.edges.prefix(300)) { e in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(e.kind.rawValue): \(e.name)").font(.caption.weight(.semibold))
                    Text("\(e.from) → \(e.to)").font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                }
            }
            if r.edges.count > 300 { Text("\(r.edges.count - 300) more in the shared report.").font(.caption) }
        } header: { Text("Dependency Explorer") } footer: {
            Text("A link is recorded only when the same name appears in both files (a data file naming a texture or effect, a model naming an external texture, an OIV installing a file). \(r.externalNames.count) name(s) point to the game's own assets.")
        }
    }

    private var formatsSection: some View {
        SwiftUI.Section {
            ForEach(FormatSupport.table) { f in
                VStack(alignment: .leading, spacing: 2) {
                    Text(".\(f.ext) — \(f.name)").font(.subheadline.weight(.semibold))
                    Text("Inspect: " + f.inspect).font(.caption).foregroundStyle(.secondary)
                    Text("Optimise: " + f.optimise).font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: { Text("What each GTA V format supports") }
    }

    private func repairResultSection(_ r: UniversalModEngine.OptimizeResult) -> some View {
        SwiftUI.Section {
            Text(repairTarget).font(.footnote.monospaced())
            if let i = r.integrity { Text(i.summary).font(.footnote).foregroundStyle(i.passed ? Color.green : Color.red) }
            Text(repairDeclaredLine(r)).font(.footnote)
            ForEach(Array(r.log.suffix(6).enumerated()), id: \.offset) { Text($0.element).font(.caption).foregroundStyle(.secondary) }
            if let out = r.outputURL {
                SaveToFilesButton(title: "Save repaired mod to Files", filename: out.lastPathComponent, source: .file(out), onSaved: { StudioStorage.exportSaved($0, policy: .current()) })
                ShareLink(item: out) { Label("Share", systemImage: "square.and.arrow.up") }
            } else {
                Text("Nothing was exported.").font(.footnote.weight(.semibold))
            }
        } header: { Text("Repair result") }
    }

    // MARK: Actions

    /// Staged copies are temporary (deleted on close unless the storage policy keeps imports).
    private func releaseSources() {
        for s in sources { StudioStorage.release(importedCopy: s, policy: .current(), keepAnswer: false) }
    }

    private func pick() {
        ModDocumentPicker.present(folder: false, multiple: true) { urls in
            guard !urls.isEmpty else { return }
            releaseSources()
            busy = true; status = "Copying into app storage…"; report = nil; repairResult = nil
            Task.detached(priority: .userInitiated) {
                do {
                    var staged: [URL] = []
                    for u in urls { staged.append(try ImportStager.stage(u)) }
                    await MainActor.run { sources = staged; busy = false; analyze() }
                } catch {
                    await MainActor.run { busy = false; errorText = error.localizedDescription }
                }
            }
        }
    }

    private func analyze() {
        let inputs = sources
        guard !inputs.isEmpty else { return }
        let options = StudioProcessingSettings.options()
        let flag = CancelFlag(); cancel = flag
        busy = true; status = "Starting…"
        Task.detached(priority: .userInitiated) {
            do {
                let r = try ModIntelligence.analyze(inputs, options: options, cancel: flag) { s in Task { @MainActor in status = s } }
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("mod_lab_report.md")
                try? ModIntelligence.markdown(r).write(to: file, atomically: true, encoding: .utf8)
                await MainActor.run { report = r; reportFile = file; busy = false }
            } catch {
                await MainActor.run { busy = false; errorText = flag.isSet ? "Cancelled." : error.localizedDescription }
            }
        }
    }

    private func runRepair(_ action: RepairAction, mod: String) {
        guard let input = sources.first(where: { $0.lastPathComponent == mod }) ?? (sources.count == 1 ? sources.first : nil) else {
            errorText = "Repair one mod at a time: this problem involves several mods."
            return
        }
        let options = StudioProcessingSettings.options()
        let flag = CancelFlag(); cancel = flag
        busy = true; status = "\(action.rawValue)…"; repairResult = nil; repairTarget = input.lastPathComponent + " — " + action.rawValue
        Task.detached(priority: .userInitiated) {
            do {
                let outDir = try StudioStorage.makeExportDirectory()
                let r = try ModIntelligence.repair(input, action: action, outputDirectory: outDir, base: options, cancel: flag) { s in Task { @MainActor in status = s } }
                await MainActor.run { repairResult = r; busy = false }
            } catch {
                await MainActor.run { busy = false; errorText = flag.isSet ? "Cancelled; nothing was exported." : error.localizedDescription }
            }
        }
    }

    // MARK: Helpers

    private func categoryLine(_ r: ModIntelligenceReport) -> String {
        let parts = r.categories.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key.rawValue) (\($0.value))" }
        return parts.isEmpty ? "No category detected" : "Detected: " + parts.joined(separator: ", ")
    }

    private func repairDeclaredLine(_ r: UniversalModEngine.OptimizeResult) -> String {
        let size = "File \(ByteCountFormatter.string(fromByteCount: Int64(r.inputBytes), countStyle: .file)) → \(ByteCountFormatter.string(fromByteCount: Int64(r.outputBytes), countStyle: .file))"
        guard r.declaredBefore > 0 else { return size }
        return size + " • graphics memory the game allocates \(GraphicsBudget.mb(r.declaredBefore)) → \(GraphicsBudget.mb(r.declaredAfter))"
    }

    private func icon(_ s: BloodFXCheck.Status) -> String {
        switch s { case .pass: return "checkmark.circle.fill"; case .warning: return "exclamationmark.triangle.fill"; case .fail: return "xmark.octagon.fill"; case .notApplicable: return "minus.circle" }
    }
    private func color(_ s: BloodFXCheck.Status) -> Color {
        switch s { case .pass: return .green; case .warning: return .orange; case .fail: return .red; case .notApplicable: return .secondary }
    }
}

private struct DiagnosticRow: View {
    let d: ModDiagnostic
    let repair: (RepairAction) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(d.severity.label) • \(d.mod)").font(.caption.weight(.bold)).foregroundStyle(tint)
            if !d.asset.isEmpty { Text(d.asset).font(.caption.monospaced()).lineLimit(2) }
            Text(d.what).font(.footnote)
            Text("Why it matters: " + d.why).font(.caption).foregroundStyle(.secondary)
            if let m = d.manual { Text("Needs you: " + m).font(.caption).foregroundStyle(.secondary) }
            if let a = d.repair {
                Button { repair(a) } label: { Label(a.rawValue, systemImage: "wrench.and.screwdriver") }.buttonStyle(.bordered).font(.caption)
            }
        }
    }
    private var tint: Color {
        switch d.severity { case .error: return .red; case .warning: return .orange; case .info: return .secondary }
    }
}
