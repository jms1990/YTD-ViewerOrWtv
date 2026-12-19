import SwiftUI
import UIKit
#if canImport(Vision)
import Vision
#endif

/// Black Port GTA V — iOS Runtime target. Keeps apart: this device's hardware and the memory iOS gives the game
/// (BlackPortRuntime, estimated or calibrated from the port's log), YTD Studio's own memory (not counted), and the
/// mod's estimated runtime memory (BlackPortEstimator: archive storage, CPU conversion, GPU textures, temporary
/// load memory, peak). The game's private memory is never read: every runtime figure is an estimate from the
/// port's published rules, labelled as such. Nothing here was tested in the game unless the user marks it.
struct BlackPortView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var runtime = BlackPortView.loadRuntime()
    @State private var preset: BlackPortPreset = .balanced
    @State private var customMB: Double = 256
    @State private var protection = BlackPortProtection.current()
    @State private var fileRule = PortFileMemoryRule.current()
    @State private var compat: BlackPortCompatibilityReport?
    @State private var package: BlackPortPackage?
    @State private var packageReport: URL?
    @State private var inspector: [BloodInspectorEntry] = []
    @State private var source: URL?
    @State private var estimate: ModRuntimeEstimate?
    @State private var chain: BloodChainReport?
    @State private var install: [OIVInstallItem] = []
    @State private var portReport: IOSPortReport?
    @State private var gameIndex: PortGameIndex?
    @State private var result: BlackPortResult?
    @State private var resultChain: BloodChainReport?
    @State private var logAnalysis: PortLogAnalysis?
    @State private var logText = ""
    @State private var testedInGame = false
    @State private var confirmedInGame = false
    @State private var busy = false
    @State private var status = ""
    @State private var cancel = CancelFlag()
    @State private var errorText: String?
    @State private var reportFile: URL?

    var body: some View {
        NavigationStack {
            List {
                runtimeSection
                presetSection
                modSection
                if busy {
                    SwiftUI.Section {
                        HStack { ProgressView(); Text(status).font(.footnote).lineLimit(2) }
                        Button("Cancel", role: .destructive) { cancel.set() }
                    }
                }
                if let estimate { figures(estimate, title: "Estimated runtime memory (original)") }
                if let chain { chainSections(chain, title: "Blood effect chain (original)") }
                if !install.isEmpty { installSection }
                if estimate != nil, !busy {
                    SwiftUI.Section {
                        Button { optimize(extraCaps: result?.caps ?? [:]) } label: { Label("Optimise for \(preset.rawValue)", systemImage: "memorychip") }
                    } footer: {
                        Text("Reduces the textures with the largest GPU cost first (whole mip levels; single-level textures resampled), keeps formats, alpha and mip chains, and keeps blood, decal and wound textures at their floor (256 px), except in a file over the per-file limit the port refused: there they go down to \(PortFileMemoryRule.minimumEdge) px, because a refused file shows none of its textures. Exports through the iOS port path, then measures the export again.")
                    }
                }
                if let result { resultSections(result) }
                if result != nil || estimate != nil { compatibilitySection }
                if source != nil { packageSection }
                feedbackSection
            }
            .navigationTitle("Black Port Runtime")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { cancel.set(); release(); dismiss() } } }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                if busy {
                    cancel.set()
                    status = "iOS memory warning — stopping Black Port optimization at the next safe checkpoint. Original mod preserved."
                }
            }
            .alert("Black Port", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) { errorText = nil }
            } message: { Text(errorText ?? "") }
            .onChange(of: runtime) { r in Self.saveRuntime(r); reestimate() }
        }
    }

    // MARK: Sections

    private var runtimeSection: some View {
        SwiftUI.Section {
            let d = DeviceProfile.current()
            Text("Device: \(d.marketingName ?? d.identifier) • \(Int(d.physicalMemory >> 20)) MB RAM").font(.caption)
            VStack(alignment: .leading) {
                Text("Game memory limit: \(runtime.limitMB) MB").font(.footnote)
                Slider(value: Binding(get: { Double(runtime.limitMB) }, set: { runtime.limitMB = Int($0); runtime.source = "set by you" }),
                       in: 1024...16384, step: 64)
            }
            Toggle("GPU reads BC textures (iOS 16.4+, Apple GPU family with BC)", isOn: $runtime.gpuReadsBC).font(.footnote)
            Toggle("BC1 converted to ASTC (Apple2+ GPUs)", isOn: $runtime.astcBC1).font(.footnote).disabled(runtime.gpuReadsBC)
            Stepper("Skip largest mip from \(runtime.bigMipSkipSide == 0 ? "off" : "\(runtime.bigMipSkipSide)²")", value: $runtime.bigMipSkipSide, in: 0...4096, step: 256).font(.footnote)
            Toggle("Lite build (skips the largest level above 128²)", isOn: $runtime.lite).font(.footnote)
            Stepper("Resources loading at once: \(runtime.concurrentLoads)", value: $runtime.concurrentLoads, in: 1...8).font(.footnote)
            Text("Game reserve \(BlackPortRuntime.gameReserveMB) MB • modeled texture ceiling \(runtime.engineVideoMemoryMB) MB (not free memory) • \(runtime.source)")
                .font(.caption2).foregroundStyle(.secondary)
            Button("Estimate again from this device") { runtime = BlackPortRuntime.estimated() }.font(.footnote)
            Button { importIndex() } label: { Label(gameIndex == nil ? "Import the game's file index (optional)" : "Game file index: \(gameIndex!.paths.count) files", systemImage: "list.bullet.rectangle") }
                .font(.footnote)
        } header: { Text("Black Port GTA V — iOS Runtime") } footer: {
            Text("Rules from the GTA V iOS port's published source (MIT): limit − 1800 MB for textures, halved when BC is decoded; BC2/3/7 decoded to RGBA8, BC4 → R8, BC5 → RG8, BC1 → ASTC; largest mip skipped at 512² when decoded. YTD Studio's own memory isn't part of these figures, and the game's memory is never read. Import the port's log (below) to calibrate. No project named \"Black Port\" could be found online: this target follows that port's source.")
        }
    }

    private var presetSection: some View {
        SwiftUI.Section {
            Picker("Preset", selection: $preset) { ForEach(BlackPortPreset.allCases) { Text($0.rawValue).tag($0) } }
            if preset == .custom {
                VStack(alignment: .leading) {
                    Text("Budget for this mod: \(Int(customMB)) MB").font(.footnote)
                    Slider(value: $customMB, in: 16...Double(max(64, runtime.limitMB)), step: 8)
                }
            }
            Text("Budget: \(GraphicsBudget.mb(preset.budgetBytes(runtime, customMB: Int(customMB)))) estimated peak for this mod").font(.caption)
            VStack(alignment: .leading) {
                Text("Safety margin: plan \(Int(protection.safetyMarginPercent)) % below the budget").font(.footnote)
                Slider(value: $protection.safetyMarginPercent, in: 0...40, step: 1)
            }
            DisclosureGroup("Smallest size per kind of texture") {
                floorStepper("Blood decals", $protection.bloodDecals)
                floorStepper("Blood & wound textures", $protection.bloodTextures)
                floorStepper("Particle effects", $protection.particles)
                floorStepper("Ground & surface effects", $protection.groundEffects)
                floorStepper("Alpha-heavy textures", $protection.alphaHeavy)
                floorStepper("Other mod textures", $protection.other)
                Text("Other textures are reduced first, then alpha-heavy, ground, particles, blood, and blood decals last. \"Never\" keeps that kind at full size.").font(.caption2).foregroundStyle(.secondary)
            }.font(.footnote)
            .onChange(of: protection) { p in p.save() }
            VStack(alignment: .leading, spacing: 4) {
                Text(fileRule.summary).font(.caption2)
                Toggle("Set a per-file limit yourself", isOn: Binding(get: { fileRule.userLimitMB != nil }, set: { fileRule.userLimitMB = $0 ? 64 : nil })).font(.footnote)
                if let l = fileRule.userLimitMB {
                    Stepper("Per-file limit: \(l) MB (port's measure)", value: Binding(get: { l }, set: { fileRule.userLimitMB = $0 }), in: 4...1024, step: 4).font(.footnote)
                }
                if !fileRule.refusals.isEmpty {
                    ForEach(Array(fileRule.refusals.enumerated()), id: \.offset) { _, r in
                        Text(String(format: "Refused: %@ at %.1f MB", r.file, r.reportedMB) + (r.modelBytes.map { " (YTD Studio's figure \(GraphicsBudget.mb($0)))" } ?? "")).font(.caption2.monospaced())
                    }
                    Button("Forget the learned limit", role: .destructive) { fileRule.refusals = [] }.font(.footnote)
                }
            }
            .onChange(of: fileRule) { r in r.save() }
        } header: { Text("Preset") } footer: {
            Text("Ultra/High/Balanced/Aggressive/Extreme take 40/25/15/8/4 % of the texture headroom left after the game's own 1800 MB (YTD Studio's choice, shown so you can check it). Custom sets the budget in MB. The budget is compared with the estimated peak (resident + loads at once), not the file size.")
        }
    }

    private func floorStepper(_ label: String, _ v: Binding<Int>) -> some View {
        Stepper(value: v, in: 0...4096, step: 32) {
            Text("\(label): \(v.wrappedValue == 0 ? "never reduce" : "\(v.wrappedValue) px")").font(.footnote)
        }
    }

    private var modSection: some View {
        SwiftUI.Section {
            Button { pick() } label: { Label("Import a mod (OIV, ZIP, RPF, YTD, YPT…)", systemImage: "square.and.arrow.down") }.disabled(busy)
            if let source { Text(source.lastPathComponent).font(.footnote.monospaced()) }
        } header: { Text("Mod") }
    }

    @ViewBuilder private func figures(_ e: ModRuntimeEstimate, title: String) -> some View {
        SwiftUI.Section {
            row("Archive storage", e.archiveStorage)
            row("CPU conversion (decode) peak", e.cpuDecodePeak)
            row("GPU texture memory", e.gpuTextures)
            row("Engine segments (RSC7 system + graphics)", e.engineCounted)
            row("Temporary load memory (\(e.runtime.concurrentLoads) at once)", e.loadPeak)
            row("Estimated peak", e.peak)
            Text("\(e.textureCount) textures • GPU textures use \(e.runtime.engineVideoMemoryMB > 0 ? String(format: "%.1f", Double(e.gpuTextures) / Double(e.runtime.engineVideoMemoryMB << 20) * 100) : "–") % of the engine's video memory")
                .font(.caption2).foregroundStyle(.secondary)
            ForEach(e.responsible.prefix(6)) { f in
                Text("\(f.path): peak \(GraphicsBudget.mb(f.peakBytes)), GPU \(GraphicsBudget.mb(f.gpuBytes))").font(.caption2.monospaced()).lineLimit(2)
            }
        } header: { Text(title) }
    }

    private func row(_ label: String, _ v: Int) -> some View {
        HStack { Text(label).font(.footnote); Spacer(); Text(GraphicsBudget.mb(v)).font(.footnote.monospacedDigit()) }
    }

    @ViewBuilder private func chainSections(_ c: BloodChainReport, title: String) -> some View {
        SwiftUI.Section {
            ForEach(BloodRole.allCases, id: \.self) { r in
                let assets = c.assets(r)
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(r.rawValue): \(assets.isEmpty ? "not in this mod" : c.roleStatus(r).rawValue)").font(.footnote.bold())
                        .foregroundStyle(assets.isEmpty ? Color.secondary : (c.roleStatus(r) == .valid ? Color.green : Color.orange))
                    ForEach(assets) { a in
                        Text("\(a.path)\(a.gamePath.map { " → \($0)" } ?? ""): \(a.validation.rawValue), \(a.transparentTextures)/\(a.textures) transparent, GPU \(GraphicsBudget.mb(a.gpuBytes))")
                            .font(.caption2.monospaced()).lineLimit(3)
                        ForEach(a.notes, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
                    }
                }
            }
            ForEach(c.runtimeNotes, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
        } header: { Text(title) } footer: { Text("Static checks only. Not tested in the game.") }
    }

    private var installSection: some View {
        SwiftUI.Section {
            ForEach(install) { i in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(i.operation) \(i.gamePath)").font(.caption.monospaced()).lineLimit(2)
                    Text("\(i.status.rawValue): \(i.message)").font(.caption2)
                        .foregroundStyle(i.status == .loads ? Color.green : (i.status == .ignored ? Color.red : Color.orange))
                }
            }
        } header: { Text("How the port would install this OIV") } footer: {
            Text("From the port's installer source: only <archive>, <add>, <text> and <xml> are applied; edits work on loose files only; files in an archive within an archive, and new files inside archives, aren't loaded.")
        }
    }

    @ViewBuilder private func resultSections(_ r: BlackPortResult) -> some View {
        SwiftUI.Section {
            Label(r.withinBudget ? "Within the \(GraphicsBudget.mb(r.budget)) budget (estimate)" : "Over the \(GraphicsBudget.mb(r.budget)) budget (estimate)",
                  systemImage: r.withinBudget ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(r.withinBudget ? .green : .orange).font(.footnote)
            Text("Estimated peak \(GraphicsBudget.mb(r.before.peak)) → \(GraphicsBudget.mb(r.after?.peak ?? r.before.peak)) • GPU \(GraphicsBudget.mb(r.before.gpuTextures)) → \(GraphicsBudget.mb(r.after?.gpuTextures ?? r.before.gpuTextures)) • archive \(GraphicsBudget.mb(r.before.archiveStorage)) → \(GraphicsBudget.mb(r.after?.archiveStorage ?? r.before.archiveStorage)) • \(r.passes) pass(es)")
                .font(.caption)
            if let l = r.fileLimit {
                Label(r.withinFileLimit ? "Every file within the per-file limit \(GraphicsBudget.mb(l)) (estimate)" : "\(r.overFileLimit.count) file(s) over the per-file limit \(GraphicsBudget.mb(l))",
                      systemImage: r.withinFileLimit ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(r.withinFileLimit ? Color.green : Color.orange).font(.footnote)
                ForEach(Self.graphicsLines(r), id: \.self) { Text($0).font(.caption2.monospaced()).lineLimit(2) }
            }
            if let v = r.validation {
                Label(v.passed ? "Re-read export: \(v.texturesChecked) textures keep format, mips, alpha and size limits" : "Re-read export: \(v.issues.count) problem(s)",
                      systemImage: v.passed ? "checkmark.seal" : "xmark.seal").font(.caption).foregroundStyle(v.passed ? .green : .red)
            }
            ForEach(r.log, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
            ForEach(r.overBudgetResponsible.prefix(6)) { f in
                Text("Responsible: \(f.path) \(GraphicsBudget.mb(f.peakBytes))").font(.caption2.monospaced()).foregroundStyle(.orange)
            }
            let changes = r.textureChanges
            if !changes.isEmpty {
                DisclosureGroup("Every texture, before → after (\(changes.filter(\.changed).count) changed of \(changes.count))") {
                    ForEach(changes) { c in Text(c.line).font(.caption2.monospaced()).foregroundStyle(c.changed ? Color.primary : Color.secondary) }
                }.font(.caption)
            }
            if !r.steps.isEmpty {
                DisclosureGroup("\(r.steps.count) texture step(s)") {
                    ForEach(Array(r.steps.enumerated()), id: \.offset) { _, s in
                        Text("\(s.texture): \(s.fromEdge) → \(s.toEdge) px (−\(GraphicsBudget.mb(s.savedBytes)) GPU)").font(.caption2.monospaced())
                    }
                }.font(.caption)
            }
            if let out = r.outputURL {
                SaveToFilesButton(title: "Save \(out.lastPathComponent) to Files", filename: out.lastPathComponent, source: .file(out),
                                  onSaved: { StudioStorage.exportSaved($0, policy: .current()) })
            } else {
                Text("Nothing was exported.").font(.footnote)
            }
        } header: { Text("Result") }
        if let after = r.after, r.outputURL != nil { figures(after, title: "Estimated runtime memory (export)") }
        if let resultChain { chainSections(resultChain, title: "Blood effect chain (export)") }
        if !inspector.isEmpty { BloodInspectorSections(entries: inspector) }
    }

    private var compatibilitySection: some View {
        SwiftUI.Section {
            evidence("Structurally validated", result.map { $0.structurallyValid } ?? (portReport?.ready ?? false),
                     result == nil ? "Original checked against the port's rules" : "Export re-opened, verified and re-checked")
            evidence("Memory budget compatible (by estimation)", result?.withinBudget ?? ((estimate?.peak ?? .max) <= preset.budgetBytes(runtime, customMB: Int(customMB))),
                     "Estimated peak against the preset budget; not a measurement")
            Toggle("Tested in game (by you)", isOn: $testedInGame).font(.footnote)
            Toggle("Confirmed working in game (by you)", isOn: $confirmedInGame).font(.footnote).disabled(!testedInGame)
            if let reportFile { ShareLink(item: reportFile) { Label("Share report", systemImage: "doc.text") } }
            Button("Write report") { writeReport() }.font(.footnote)
        } header: { Text("Compatibility") } footer: {
            Text("The first two are what YTD Studio can check. The game states are only what you record after playing: YTD Studio can't test in the game.")
        }
        .onChange(of: testedInGame) { t in if !t { confirmedInGame = false } }
    }

    /// The largest files' graphics figure, before → after (YTD Studio's measure).
    static func graphicsLines(_ r: BlackPortResult) -> [String] {
        let files = (r.after?.files ?? []).filter { $0.graphicsFigure > 0 }.sorted { $0.graphicsFigure > $1.graphicsFigure }.prefix(6)
        return files.map { f in
            let lf = f.path.lowercased()
            let b = r.before.files.first { $0.path.lowercased() == lf || lf.hasSuffix($0.path.lowercased()) }
            return "\(f.path): graphics \(b.map { GraphicsBudget.mb($0.graphicsFigure) } ?? "?") → \(GraphicsBudget.mb(f.graphicsFigure))"
        }
    }

    private var packageSection: some View {
        SwiftUI.Section {
            Button { buildPackage() } label: {
                Label(result?.outputURL != nil ? "Check & package the optimised export for the Mods folder" : "Check & package this mod for the Mods folder", systemImage: "shippingbox")
            }.disabled(busy)
            if let c = compat {
                Label("Overall: \(c.overall.rawValue)", systemImage: c.overall == .compatible ? "checkmark.circle.fill" : (c.overall.installable ? "wrench.and.screwdriver" : "exclamationmark.triangle.fill"))
                    .foregroundStyle(c.overall == .compatible ? Color.green : (c.overall.installable ? Color.orange : Color.red)).font(.footnote)
                Text(BlackPortStatus.allCases.filter { c.count($0) > 0 }.map { "\($0.rawValue): \(c.count($0))" }.joined(separator: " • ")).font(.caption2)
                if !c.categories.isEmpty { Text("Categories: " + c.categories.joined(separator: ", ")).font(.caption2).foregroundStyle(.secondary) }
                DisclosureGroup("Every file (\(c.files.count))") {
                    ForEach(c.files) { f in PackageFileRow(f: f) }
                }.font(.caption)
                if !c.audio.isEmpty {
                    DisclosureGroup("Sound checks (\(c.audio.filter { !$0.ok }.count) problem(s))") {
                        ForEach(c.audio) { a in Text((a.ok ? "✓ " : "⚠️ ") + a.path + ": " + a.message).font(.caption2) }
                    }.font(.caption)
                }
            }
            if let p = package {
                Label(p.valid ? "Package verified: \(p.entries.count) file(s)" : "Package problems: \(p.validationIssues.count)", systemImage: p.valid ? "checkmark.seal" : "xmark.seal")
                    .foregroundStyle(p.valid ? Color.green : Color.red).font(.footnote)
                ForEach(p.validation + p.validationIssues, id: \.self) { Text($0).font(.caption2) }
                Text(BlackPortPackager.instructions(p)).font(.caption2).foregroundStyle(.secondary)
                if p.valid {
                    SaveToFilesButton(title: "Save \(p.url.lastPathComponent) to Files", filename: p.url.lastPathComponent, source: .file(p.url),
                                      onSaved: { StudioStorage.exportSaved($0, policy: .current()) })
                }
            }
            if let packageReport { ShareLink(item: packageReport) { Label("Share compatibility report", systemImage: "doc.text") } }
        } header: { Text("Black Port install package") } footer: {
            Text("Statuses: Compatible • Compatible after optimization • Compatible after conversion • Partially compatible • Unsupported by Black Port • Requires manual installation • Cannot be verified. Paths follow the port's Mods guide (each mod in its own folder, game paths as on PC, .oiv and .asi at the top of the mod's folder). The port's Mods folder belongs to its app, so the package is saved through Files. Structure only: nothing here was run in the game.")
        }
    }

    private func buildPackage() {
        guard let original = source else { return }
        let input = result?.outputURL ?? original
        let index = gameIndex, est = result?.after ?? estimate, rule = fileRule
        let flag = CancelFlag(); cancel = flag
        busy = true; status = "Checking against the port's install rules…"; package = nil; compat = nil; packageReport = nil
        Task.detached(priority: .userInitiated) {
            do {
                let c = try BlackPortCompatibilityValidator.validate(input, index: index, estimate: est, fileRule: rule, cancel: flag)
                let dir = try StudioStorage.makeExportDirectory()
                let p = c.files.contains(where: { !$0.leftOut && $0.status.installable && $0.destination != nil })
                    ? try BlackPortPackager.build(input, outputDirectory: dir, report: c, cancel: flag) : nil
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("black_port_compatibility.md")
                try? c.markdown.write(to: file, atomically: true, encoding: .utf8)
                await MainActor.run {
                    compat = c; package = p; packageReport = file; busy = false
                    if p == nil { errorText = "Nothing in this mod can be packaged for the Mods folder: see the report." }
                }
            } catch {
                await MainActor.run { busy = false; errorText = flag.isSet ? "Cancelled." : error.localizedDescription }
            }
        }
    }

    private func evidence(_ label: String, _ ok: Bool, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(label, systemImage: ok ? "checkmark.circle.fill" : "xmark.circle").foregroundStyle(ok ? .green : .orange).font(.footnote)
            Text(detail).font(.caption2).foregroundStyle(.secondary)
        }
    }

    private var feedbackSection: some View {
        SwiftUI.Section {
            Button { importLog() } label: { Label("Import the port's log, a crash log or a screenshot", systemImage: "doc.text.magnifyingglass") }.disabled(busy)
            TextField("…or paste the error text", text: $logText, axis: .vertical).font(.caption.monospaced()).lineLimit(3...8)
            if !logText.isEmpty { Button("Read pasted text") { readLog(logText) } }
            if let a = logAnalysis {
                ForEach(a.findings) { f in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.kind.rawValue + (f.file.map { ": \($0)" } ?? "")).font(.caption.bold())
                        Text(f.line).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(3)
                        let advice = PortLogParser.advice(f)
                        if !advice.isEmpty { Text(advice).font(.caption2) }
                    }
                }
                if a.findings.isEmpty { Text("No line the port writes about mods or memory was recognised.").font(.caption) }
                if a.limitMB != nil || a.gpuReadsBC != nil {
                    Button("Use the log's memory limit and BC support") { runtime = a.apply(to: runtime) }.font(.footnote)
                }
                if result != nil || estimate != nil, !busy, !a.failingFiles.isEmpty || a.findings.contains(where: { $0.kind == .outOfMemory }) {
                    Button { reoptimizeFromLog(a) } label: { Label("Re-optimise only the files the log blames", systemImage: "arrow.triangle.2.circlepath") }
                }
            }
        } header: { Text("Game testing feedback") } footer: {
            Text("The port's log is in its Settings › This device. Lines about left-out mods, files over 16 MB, versions and memory are read; the blamed files' textures are halved once more and everything else keeps its current settings. A \"needs N MB of graphics memory, too much to load\" line sets the per-file limit to half of N (the port's limit is lower than N but not published), calibrated against the file this screen last exported — or the imported mod if nothing was exported here — and halves again with each new refusal.")
        }
    }

    // MARK: Actions

    static func loadRuntime() -> BlackPortRuntime {
        if let d = UserDefaults.standard.data(forKey: "blackport.runtime"), let r = try? JSONDecoder().decode(BlackPortRuntime.self, from: d) { return r }
        return BlackPortRuntime.estimated()
    }
    static func saveRuntime(_ r: BlackPortRuntime) {
        if let d = try? JSONEncoder().encode(r) { UserDefaults.standard.set(d, forKey: "blackport.runtime") }
    }

    private func release() {
        if let source { StudioStorage.release(importedCopy: source, policy: .current(), keepAnswer: false) }
    }

    private func pick() {
        ModDocumentPicker.present(folder: false, multiple: false) { urls in
            guard let url = urls.first else { return }
            release()
            busy = true; status = "Copying into app storage…"; estimate = nil; chain = nil; result = nil; resultChain = nil; install = []; compat = nil; package = nil; packageReport = nil
            testedInGame = false; confirmedInGame = false
            Task.detached(priority: .userInitiated) {
                do {
                    let staged = try ImportStager.stage(url)
                    await MainActor.run { source = staged; busy = false; analyze() }
                } catch {
                    await MainActor.run { busy = false; errorText = error.localizedDescription }
                }
            }
        }
    }

    private func analyze() {
        guard let input = source else { return }
        let rt = runtime, index = gameIndex
        let options = BlackPortOptimizer.budgetOptions(StudioProcessingSettings.options())
        let flag = CancelFlag(); cancel = flag
        busy = true; status = "Measuring textures, resources and effects…"
        Task.detached(priority: .userInitiated) {
            do {
                let profile = try ModIntegrity.profile(input, options: options, cancel: flag, deep: true)
                let e = BlackPortEstimator.estimate(profile, runtime: rt)
                let plan = input.pathExtension.lowercased() == "oiv" ? ((try? OIVPackage.open(input).0).map { PortOIVResolver.plan($0, index: index) } ?? []) : []
                let report = try? IOSPortCompatibility.check(input, cancel: flag)
                let c = BloodChainAnalyzer.analyze(original: profile, estimate: e, install: plan, portReport: report)
                await MainActor.run {
                    estimate = e; install = plan; portReport = report; chain = c.assets.isEmpty ? nil : c; busy = false
                    profileCache = profile
                }
            } catch {
                await MainActor.run { busy = false; errorText = flag.isSet ? "Cancelled." : error.localizedDescription }
            }
        }
    }

    @State private var profileCache: ModFunctionalityProfile?

    private func reestimate() {
        guard let p = profileCache else { return }
        estimate = BlackPortEstimator.estimate(p, runtime: runtime)
    }

    private func optimize(extraCaps: [String: [String: Int]]) {
        guard let input = source else { return }
        let rt = runtime, pr = preset, mb = Int(customMB), plan = install, original = profileCache, prot = protection, rule = fileRule
        let base = StudioProcessingSettings.options()
        let flag = CancelFlag(); cancel = flag
        busy = true; status = "Starting…"; testedInGame = false; confirmedInGame = false
        Task.detached(priority: .userInitiated) {
            do {
                let dir = try StudioStorage.makeExportDirectory()
                let r = try BlackPortOptimizer.optimize(input, outputDirectory: dir, runtime: rt, preset: pr, customMB: mb, base: base, extraCaps: extraCaps,
                                                        protection: prot, fileRule: rule, cancel: flag) { s in Task { @MainActor in status = s } }
                var c: BloodChainReport?
                var insp: [BloodInspectorEntry] = []
                if let out = r.outputURL, let original, let after = r.after {
                    let exported = try? ModIntegrity.profile(out, options: BlackPortOptimizer.budgetOptions(base), cancel: flag, deep: true)
                    c = BloodChainAnalyzer.analyze(original: original, estimate: after, install: plan, exported: exported, portReport: r.port?.after)
                    insp = BloodEffectInspector.inspect(original: original, estimate: after, install: plan, exported: exported, portReport: r.port?.after)
                }
                let inspected = insp
                await MainActor.run { result = r; resultChain = (c?.assets.isEmpty ?? true) ? nil : c; inspector = inspected; compat = nil; package = nil; busy = false }
            } catch {
                await MainActor.run { busy = false; errorText = flag.isSet ? "Cancelled." : error.localizedDescription }
            }
        }
    }

    private func readLog(_ text: String) { logAnalysis = PortLogParser.parse(text) }

    private func reoptimizeFromLog(_ a: PortLogAnalysis) {
        guard let base = result?.before ?? estimate else { return }
        var rt = runtime
        if a.limitMB != nil || a.gpuReadsBC != nil { rt = a.apply(to: rt); runtime = rt }
        let caps = PortLogParser.caps(for: a, estimate: base, existing: result?.caps ?? [:])
        if caps.matched.isEmpty { errorText = "None of the files the log names are in this mod."; return }
        // The files the game loaded: this screen's last export if there is one, otherwise the imported mod.
        var rule = fileRule
        rule.record(a, loaded: result?.after ?? estimate)
        fileRule = rule; rule.save()
        optimize(extraCaps: caps.caps)
    }

    private func importIndex() {
        ModDocumentPicker.present(folder: false, multiple: false) { urls in
            guard let url = urls.first else { return }
            let ok = url.startAccessingSecurityScopedResource(); defer { if ok { url.stopAccessingSecurityScopedResource() } }
            guard let text = try? String(contentsOf: url, encoding: .utf8) else { errorText = "That file isn't text."; return }
            let i = PortGameIndex.parse(text)
            if i.paths.isEmpty { errorText = "No game paths found. The port writes the index to Library/Caches/game-file-index.txt."; return }
            gameIndex = i
            if source != nil { analyze() }
        }
    }

    private func importLog() {
        ModDocumentPicker.present(folder: false, multiple: false) { urls in
            guard let url = urls.first else { return }
            let ok = url.startAccessingSecurityScopedResource(); defer { if ok { url.stopAccessingSecurityScopedResource() } }
            if ["png", "jpg", "jpeg", "heic"].contains(url.pathExtension.lowercased()) {
                #if canImport(Vision)
                guard let image = UIImage(contentsOfFile: url.path)?.cgImage else { errorText = "That image couldn't be opened."; return }
                busy = true; status = "Reading the screenshot…"
                Task.detached(priority: .userInitiated) {
                    let text = Self.recognize(image)
                    await MainActor.run { busy = false; logText = text; readLog(text) }
                }
                #else
                errorText = "Reading screenshots needs the Vision framework."
                #endif
                return
            }
            guard let data = try? Data(contentsOf: url) else { errorText = "That file couldn't be read."; return }
            let text = String(decoding: data, as: UTF8.self)
            logText = String(text.suffix(20000)); readLog(text)
        }
    }

    #if canImport(Vision)
    nonisolated static func recognize(_ image: CGImage) -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
    #endif

    private func writeReport() {
        var s = "# Black Port GTA V — iOS Runtime report\n\n"
        s += "Mod: \(source?.lastPathComponent ?? "–")\n\nRuntime: limit \(runtime.limitMB) MB (\(runtime.source)), GPU reads BC: \(runtime.gpuReadsBC ? "yes" : "no"), engine video memory \(runtime.engineVideoMemoryMB) MB.\n"
        s += "Preset: \(preset.rawValue), budget \(GraphicsBudget.mb(preset.budgetBytes(runtime, customMB: Int(customMB)))).\n\n"
        func fig(_ e: ModRuntimeEstimate, _ t: String) {
            s += "## \(t)\n\n- Archive storage: \(GraphicsBudget.mb(e.archiveStorage))\n- CPU conversion peak: \(GraphicsBudget.mb(e.cpuDecodePeak))\n- GPU textures: \(GraphicsBudget.mb(e.gpuTextures))\n- Temporary load memory: \(GraphicsBudget.mb(e.loadPeak))\n- Estimated peak: \(GraphicsBudget.mb(e.peak))\n\n"
        }
        if let e = estimate { fig(e, "Original (estimate)") }
        if let a = result?.after { fig(a, "Export (estimate)") }
        s += "## Compatibility\n\n"
        s += "- Structurally validated: \((result?.structurallyValid ?? portReport?.ready ?? false) ? "yes" : "no")\n"
        s += "- Memory budget compatible by estimation: \((result?.withinBudget ?? false) ? "yes" : "no")\n"
        s += "- Tested in game: \(testedInGame ? "yes (recorded by the user)" : "no")\n"
        s += "- Confirmed working in game: \(confirmedInGame ? "yes (recorded by the user)" : "no")\n\n"
        if let r = result, !r.withinBudget { s += "Responsible: " + r.overBudgetResponsible.prefix(8).map { "\($0.path) \(GraphicsBudget.mb($0.peakBytes))" }.joined(separator: ", ") + "\n\n" }
        if !install.isEmpty { s += "## Port install plan\n\n" + install.map { "- \($0.operation) `\($0.gamePath)`: \($0.status.rawValue). \($0.message)" }.joined(separator: "\n") + "\n\n" }
        if let c = resultChain ?? chain { s += c.markdown }
        if let r = result {
            if let l = r.fileLimit {
                s += "## Per-file graphics limit\n\n\(fileRule.summary)\n\nLimit used: \(GraphicsBudget.mb(l)) • "
                s += (r.withinFileLimit ? "every file within it (estimate)" : "over: " + r.overFileLimit.map { "\($0.path) \(GraphicsBudget.mb($0.graphicsFigure))" }.joined(separator: ", ")) + "\n\n"
            }
            let changes = r.textureChanges
            if !changes.isEmpty { s += "## Textures before → after (re-read from the export)\n\n" + changes.map { "- " + $0.line }.joined(separator: "\n") + "\n\n" }
        }
        if let c = compat { s += c.markdown + "\n" }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("black_port_report.md")
        try? s.write(to: file, atomically: true, encoding: .utf8)
        reportFile = file
    }
}


/// One file of the Black Port compatibility report.
struct PackageFileRow: View {
    let f: BlackPortFileVerdict
    private var color: Color { f.leftOut ? .secondary : (f.status == .compatible ? .green : (f.status.installable ? .orange : .red)) }
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(f.path + (f.destination.map { " → Mods/" + $0 } ?? "")).font(.caption2.monospaced()).lineLimit(3)
            Text((f.leftOut ? "Left out" : f.status.rawValue) + ": " + f.reasons.joined(separator: " ")).font(.caption2).foregroundStyle(color)
        }
    }
}

/// Shows the Blood Effect Dependency Inspector categories (used by Black Port and Mod Lab).
struct BloodInspectorSections: View {
    let entries: [BloodInspectorEntry]
    var body: some View {
        ForEach(entries) { e in
            SwiftUI.Section {
                if !e.required.isEmpty { line("Required", e.required) }
                if !e.found.isEmpty { line("Found", e.found) }
                if !e.missing.isEmpty { line("Not in the mod", e.missing) }
                if !e.unsupported.isEmpty { line("Not supported by the port", e.unsupported) }
                if !e.brokenReferences.isEmpty { line("Broken references", e.brokenReferences) }
                if e.gpuBytes > 0 { Text("Estimated GPU memory \(GraphicsBudget.mb(e.gpuBytes))").font(.caption) }
                if !e.changedByOptimization.isEmpty { line("Changed by optimisation", e.changedByOptimization) }
                if let v = e.structurallyValid { Text("Structural validation: \(v ? "passed" : "failed")").font(.caption).foregroundStyle(v ? .green : .red) }
                ForEach(e.blockers, id: \.self) { Label($0, systemImage: "exclamationmark.octagon").font(.caption).foregroundStyle(.red) }
                ForEach(e.notes, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
            } header: { Text("\(e.category.rawValue): \(e.status)") }
        }
    }
    private func line(_ label: String, _ items: [String]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption.bold())
            Text(items.prefix(12).joined(separator: ", ") + (items.count > 12 ? " … (+\(items.count - 12))" : "")).font(.caption2.monospaced()).lineLimit(6)
        }
    }
}

/// Mod Lab ▸ Blood Effect Dependency Inspector: runs the inspector on the imported mods (static checks only).
struct BloodInspectorView: View {
    let sources: [URL]
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [BloodInspectorEntry] = []
    @State private var busy = true
    @State private var errorText: String?
    @State private var reportFile: URL?

    var body: some View {
        NavigationStack {
            List {
                if busy { HStack { ProgressView(); Text("Reading resources and references…").font(.footnote) } }
                if let errorText { Text(errorText).font(.footnote).foregroundStyle(.red) }
                if !entries.isEmpty {
                    SwiftUI.Section {
                        Text("Parser and structural checks only. Nothing here was tested in Black Port / the GTA V iOS port.").font(.caption)
                        if let reportFile { ShareLink(item: reportFile) { Label("Share report", systemImage: "doc.text") } }
                    }
                    BloodInspectorSections(entries: entries)
                }
            }
            .navigationTitle("Blood Effect Dependencies").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task { await run() }
        }
    }

    private func run() async {
        let srcs = sources, rt = BlackPortView.loadRuntime(), options = StudioProcessingSettings.options()
        let r: Result<[BloodInspectorEntry], Error> = await Task.detached(priority: .userInitiated) {
            do {
                var all: [BloodInspectorEntry] = []
                for src in srcs {
                    let profile = try ModIntegrity.profile(src, options: options, deep: true)
                    let est = BlackPortEstimator.estimate(profile, runtime: rt)
                    let plan = src.pathExtension.lowercased() == "oiv" ? ((try? OIVPackage.open(src).0).map { PortOIVResolver.plan($0) } ?? []) : []
                    let rep = try? IOSPortCompatibility.check(src)
                    let e = BloodEffectInspector.inspect(original: profile, estimate: est, install: plan, portReport: rep)
                    all = all.isEmpty ? e : zip(all, e).map { a, b in
                        var m = a
                        m.required += b.required; m.found += b.found; m.missing += b.missing; m.unsupported += b.unsupported
                        m.brokenReferences += b.brokenReferences; m.gpuBytes += b.gpuBytes; m.peakBytes += b.peakBytes; m.blockers += b.blockers
                        m.structurallyValid = [a.structurallyValid, b.structurallyValid].compactMap { $0 }.isEmpty ? nil : !([a.structurallyValid, b.structurallyValid].contains(false))
                        m.notes = Array(Set(a.notes + b.notes)).sorted()
                        return m
                    }
                }
                return .success(all)
            } catch { return .failure(error) }
        }.value
        busy = false
        switch r {
        case .success(let e):
            entries = e
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("blood_effect_dependencies.md")
            try? BloodEffectInspector.markdown(e).write(to: file, atomically: true, encoding: .utf8)
            reportFile = file
        case .failure(let e): errorText = e.localizedDescription
        }
    }
}
