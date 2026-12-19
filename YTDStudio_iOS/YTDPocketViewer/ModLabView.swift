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
    @State private var showAudioInspector = false
    @State private var previewOIV: OIVPreviewTarget?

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
            .sheet(isPresented: $showAudioInspector) { WeaponAudioInspectorView(sources: sources) }
            .sheet(item: $previewOIV) { OIVPreviewView(url: $0.url) }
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
                Button { showAudioInspector = true } label: { Label("Weapon Audio Inspector", systemImage: "speaker.wave.3") }.disabled(busy)
                ForEach(sources.filter { $0.pathExtension.lowercased() == "oiv" }, id: \.self) { u in
                    Button { previewOIV = OIVPreviewTarget(url: u) } label: { Label("OIV installation preview: \(u.lastPathComponent)", systemImage: "list.bullet.rectangle") }.disabled(busy)
                }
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
                    Text(FormatCapability.allCases.map { (f.capabilities.contains($0) ? "✓ " : "✗ ") + $0.rawValue }.joined(separator: "  ") + "  ✗ Confirmed in Black Port")
                        .font(.caption2.monospaced()).foregroundStyle(.secondary)
                }
            }
        } header: { Text("What each GTA V format supports") } footer: {
            Text("✓ = implemented and covered by the regression tests. Nothing is marked confirmed in Black Port: YTD Studio cannot run the game.")
        }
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
                if let m = manifestFile(r) { ShareLink(item: m) { Label("Processing manifest (every file)", systemImage: "list.bullet.clipboard") } }
            } else {
                Text("Nothing was exported.").font(.footnote.weight(.semibold))
            }
        } header: { Text("Repair result") }
    }

    private func manifestFile(_ r: UniversalModEngine.OptimizeResult) -> URL? {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("processing_manifest.md")
        return (try? ProcessingManifest.markdown(r, title: repairTarget).write(to: u, atomically: true, encoding: .utf8)) != nil ? u : nil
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


/// Weapon (and other) audio in the imported mods: containers, streams, codecs, rates, decoded size and problems.
struct WeaponAudioInspectorView: View {
    let sources: [URL]
    @Environment(\.dismiss) private var dismiss
    @State private var report: WeaponAudioReport?
    @State private var skipped: [String] = []
    @State private var busy = true
    @State private var reportFile: URL?

    var body: some View {
        NavigationStack {
            List {
                if busy { HStack { ProgressView(); Text("Reading audio containers…").font(.footnote) } }
                if let r = report {
                    SwiftUI.Section {
                        LabeledContent("Audio files", value: "\(r.files.count) (\(r.files.filter(\.weapon).count) weapon-related)")
                        LabeledContent("Encoded size", value: GraphicsBudget.mb(r.encodedBytes))
                        LabeledContent("Decoded PCM (estimate)", value: GraphicsBudget.mb(r.decodedBytes))
                        Text("Parser and structural checks only. Nothing here was tested in Black Port or in GTA V.").font(.caption)
                        if let reportFile { ShareLink(item: reportFile) { Label("Share report", systemImage: "doc.text") } }
                    }
                    SwiftUI.Section("Findings") {
                        if r.findings.isEmpty { Text("No problems found in the containers that could be read.").font(.footnote) }
                        ForEach(r.findings) { f in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.severity.rawValue).font(.caption.bold()).foregroundStyle(f.severity == .problem ? .red : f.severity == .warning ? .orange : .secondary)
                                Text(f.message).font(.footnote)
                                Text(f.path).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                            }
                        }
                    }
                    SwiftUI.Section("Files") {
                        ForEach(r.files.indices, id: \.self) { i in
                            let f = r.files[i]
                            VStack(alignment: .leading, spacing: 2) {
                                Text((f.weapon ? "🔫 " : "") + f.path).font(.footnote.monospaced()).lineLimit(2)
                                Text("\(f.kind) • \(GraphicsBudget.mb(f.bytes)) • \(f.streams) stream(s) • \(f.codecs.joined(separator: ", "))").font(.caption)
                                Text("\(f.rates.map { "\($0) Hz" }.joined(separator: ", ")) • \(String(format: "%.1f s", f.seconds)) • decoded ≈ \(GraphicsBudget.mb(f.decodedBytes))").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    if !skipped.isEmpty {
                        SwiftUI.Section("Not readable") { ForEach(skipped, id: \.self) { Text($0).font(.caption) } }
                    }
                }
            }
            .navigationTitle("Weapon Audio").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { await run() }
        }
    }

    private func run() async {
        let srcs = sources
        let result: (WeaponAudioReport, [String]) = await Task.detached(priority: .userInitiated) {
            let work = (try? StudioFiles.makeWorkDirectory("AudioInspect")) ?? FileManager.default.temporaryDirectory
            defer { StudioFiles.finishWorkDirectory(work) }
            var skipped: [String] = []
            var files: [(String, URL)] = []
            for s in srcs {
                let scoped = s.startAccessingSecurityScopedResource()
                files += WeaponAudioInspector.collect(s, work: work, skipped: &skipped)
                if scoped { s.stopAccessingSecurityScopedResource() }
            }
            return (WeaponAudioInspector.inspect(files), skipped)
        }.value
        report = result.0; skipped = result.1; busy = false
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("weapon_audio_report.md")
        try? (WeaponAudioInspector.markdown(result.0) + (result.1.isEmpty ? "" : "\n## Not readable\n" + result.1.map { "- " + $0 }.joined(separator: "\n"))).write(to: file, atomically: true, encoding: .utf8)
        reportFile = file
    }
}


/// A file to show in a sheet.
struct OIVPreviewTarget: Identifiable { let url: URL; var id: String { url.path } }

/// Everything an OIV would install, read from its assembly and ZIP directory before anything is written.
struct OIVPreviewView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var preview: OIVInstallPreview?
    @State private var errorText: String?
    @State private var reportFile: URL?

    var body: some View {
        NavigationStack {
            List {
                if let errorText { Text(errorText).foregroundStyle(.red).font(.footnote) }
                if let p = preview {
                    SwiftUI.Section("Package") {
                        LabeledContent("Name", value: p.name.isEmpty ? "Not stated" : p.name)
                        LabeledContent("Version", value: p.version.isEmpty ? "Not stated" : p.version)
                        LabeledContent("Author", value: p.author.isEmpty ? "Not stated" : p.author)
                        LabeledContent("Files", value: "\(p.fileCount) (\(GraphicsBudget.mb(Int(min(p.contentBytes, UInt64(Int.max))))))")
                        LabeledContent("Additions", value: "\(p.additions.count)")
                        LabeledContent("Replacements", value: p.gameIndexUsed ? "\(p.replacements)" : "Unknown without the game file index")
                        LabeledContent("Deletions / text edits", value: "\(p.deletions.count) / \(p.textEdits.count)")
                        LabeledContent("Left out by the iOS port", value: "\(p.ignoredByPort)")
                        LabeledContent("Estimated storage", value: GraphicsBudget.mb(Int(min(p.estimatedStorageBytes, UInt64(Int.max)))))
                        LabeledContent("Estimated processing memory", value: GraphicsBudget.mb(Int(min(p.estimatedPeakMemory, UInt64(Int.max)))))
                        if let reportFile { ShareLink(item: reportFile) { Label("Share preview", systemImage: "doc.text") } }
                    }
                    if !p.canInstallCompletely {
                        SwiftUI.Section("Cannot be installed completely") {
                            ForEach(p.missingSources, id: \.self) { Text("Missing content file: " + $0).font(.footnote) }
                            ForEach(p.unsupported) { Text("Unsupported: \($0.displayTarget) — \($0.detail)").font(.footnote) }
                        }
                    }
                    if !p.conflicts.isEmpty { SwiftUI.Section("Conflicts") { ForEach(p.conflicts, id: \.self) { Text($0).font(.footnote.monospaced()) } } }
                    if !p.requiredArchives.isEmpty { SwiftUI.Section("Game archives it edits (must exist)") { ForEach(p.requiredArchives, id: \.self) { Text($0).font(.footnote.monospaced()) } } }
                    SwiftUI.Section("Install plan") {
                        ForEach(p.plan) { i in
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(i.operation) \(i.gamePath)").font(.footnote.monospaced()).lineLimit(3)
                                Text("\(i.status.rawValue): \(i.message)").font(.caption).foregroundStyle(i.status == .ignored ? .orange : .secondary)
                            }
                        }
                    }
                    SwiftUI.Section {
                        Text("To install automatically on the iPhone, use Black Port ▸ Optimise (or GTA V iOS port ▸ Make port-ready): the OIV is optimised and rebuilt with the same assembly, then placed in the port's Mods folder, which installs it the way OpenIV would. No PC tool or script is needed.").font(.caption)
                    }
                }
            }
            .navigationTitle("OIV preview").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                let u = url
                let r: Result<OIVInstallPreview, Error> = await Task.detached { Result { try OIVInstallPreview.make(u) } }.value
                switch r {
                case .success(let p):
                    preview = p
                    let f = FileManager.default.temporaryDirectory.appendingPathComponent("oiv_install_preview.md")
                    if (try? p.markdown.write(to: f, atomically: true, encoding: .utf8)) != nil { reportFile = f }
                case .failure(let e): errorText = e.localizedDescription
                }
            }
        }
    }
}
