import SwiftUI

/// GTA V iOS port: checks a mod against the port's own mod-loader rules (IOSPortCompatibility, from the port's
/// MIT source) and makes a port-ready copy: optimised with the current settings, resources of 16 MB or more
/// reduced until they fit, archive headers fixed (NONE → OPEN, "RPF7" bytes → the game's "7FPR"), then checked
/// again. The imported original is never changed. Nothing here was tested on the port itself.
struct IOSPortView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var source: URL?
    @State private var report: IOSPortReport?
    @State private var result: IOSPortCompatibility.ReadyResult?
    @State private var busy = false
    @State private var status = ""
    @State private var cancel = CancelFlag()
    @State private var errorText: String?
    @State private var reportFile: URL?

    var body: some View {
        NavigationStack {
            List {
                SwiftUI.Section {
                    Button { pick() } label: { Label("Import a mod (ZIP, OIV, RPF, YTD, folder files…)", systemImage: "square.and.arrow.down") }
                        .disabled(busy)
                    if let source { Text(source.lastPathComponent).font(.footnote.monospaced()) }
                    if source != nil, !busy { Button("Check again") { check() } }
                } header: { Text("Mod") } footer: {
                    Text("Checks the files against what the GTA V iOS port's mod loader accepts. The rules come from the port's published source code (MIT licence). Nothing is executed and nothing is tested in the game.")
                }
                if busy {
                    SwiftUI.Section {
                        HStack { ProgressView(); Text(status).font(.footnote).lineLimit(2) }
                        Button("Cancel", role: .destructive) { cancel.set() }
                    }
                }
                if let report { reportSections(report, title: "Check") }
                if let report, !busy, result == nil {
                    SwiftUI.Section {
                        Button { makeReady() } label: {
                            Label(report.ready ? "Optimise for the iOS port" : "Fix and optimise for the iOS port", systemImage: "iphone.gen3.badge.play")
                        }
                    } footer: {
                        Text("Uses your Settings (texture limits, preset). Resources of 16 MB or more are reduced step by step (2048, 1024, 512, 256 px) until they fit; NONE archive tables are marked OPEN and \"RPF7\" header bytes are rewritten as the game's \"7FPR\". The export is checked again before it is called ready.")
                    }
                }
                if let result { resultSections(result) }
                howToInstall
            }
            .navigationTitle("iOS Port")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { cancel.set(); release(); dismiss() } } }
            .alert("iOS Port", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) { errorText = nil }
            } message: { Text(errorText ?? "") }
        }
    }

    @ViewBuilder private func reportSections(_ r: IOSPortReport, title: String) -> some View {
        SwiftUI.Section {
            Label(r.summary, systemImage: r.ready ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .font(.footnote).foregroundStyle(r.ready ? .green : .orange)
            if let reportFile { ShareLink(item: reportFile) { Label("Share report", systemImage: "doc.text") } }
        } header: { Text(title) }
        ForEach(IOSPortFinding.Level.allCases, id: \.self) { level in
            let items = r.findings.filter { $0.level == level }
            if !items.isEmpty {
                SwiftUI.Section(level.rawValue) {
                    ForEach(items) { f in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(f.path).font(.caption.monospaced()).lineLimit(2)
                            Text(f.message).font(.caption2).foregroundStyle(.secondary)
                            if f.fix != .none { Text("Fixed by “Fix and optimise”").font(.caption2).foregroundStyle(.cyan) }
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func resultSections(_ r: IOSPortCompatibility.ReadyResult) -> some View {
        SwiftUI.Section {
            if let out = r.outputURL {
                Label(r.ready ? "Port-ready export: re-checked, nothing the port stops on or leaves out." : "Exported, but the re-check still lists problems (below).",
                      systemImage: r.ready ? "checkmark.circle.fill" : "xmark.octagon.fill")
                    .foregroundStyle(r.ready ? .green : .red).font(.footnote)
                if let o = r.optimize {
                    Text("\(Self.bytes(o.inputBytes)) → \(Self.bytes(StudioFiles.size(out))) (measured) • declared graphics memory \(GraphicsBudget.mb(o.declaredBefore)) → \(GraphicsBudget.mb(o.declaredAfter)) • \(r.passes) pass(es)").font(.caption)
                }
                ForEach(r.log, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
                SaveToFilesButton(title: "Save \(out.lastPathComponent) to Files", filename: out.lastPathComponent, source: .file(out),
                                  onSaved: { StudioStorage.exportSaved($0, policy: .current()) })
            } else {
                Text("Nothing was exported: no change was needed or possible with these settings.").font(.footnote)
                ForEach((r.optimize?.log ?? []) + r.log, id: \.self) { Text($0).font(.caption2).foregroundStyle(.secondary) }
            }
        } header: { Text("Result") }
        if r.outputURL != nil, !r.after.ready { reportSections(r.after, title: "Re-check of the export") }
    }

    private var howToInstall: some View {
        SwiftUI.Section {
            Text("• Easiest: in the port, Settings › Mods › Install a mod…, then pick the saved .zip or .oiv. (.7z isn't supported there.)")
            Text("• By hand: Files › On My iPhone › GTA V Port › Mods. Put an .oiv in as it is. Other files keep their PC (OpenIV) paths, e.g. Mods/MyCar/x64e.rpf/levels/gta5/vehicles.rpf/oracle.ytd; add-on packs go to Mods/update/x64/dlcpacks/<name>/dlc.rpf.")
            Text("• Start the game once before installing loose car or skin files, and restart it after adding or removing mods.")
            Text("• GTA V Enhanced files don't work on the port: use a mod's Legacy version.")
        } header: { Text("Installing on the port") } footer: {
            Text("From the port's docs/MODS.md. YTD Studio doesn't install into the port's folder itself.")
        }
        .font(.caption)
    }

    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }

    // MARK: Actions

    private func release() {
        if let source { StudioStorage.release(importedCopy: source, policy: .current(), keepAnswer: false) }
    }

    private func pick() {
        ModDocumentPicker.present(folder: false, multiple: false) { urls in
            guard let url = urls.first else { return }
            release()
            busy = true; status = "Copying into app storage…"; report = nil; result = nil
            Task.detached(priority: .userInitiated) {
                do {
                    let staged = try ImportStager.stage(url)
                    await MainActor.run { source = staged; busy = false; check() }
                } catch {
                    await MainActor.run { busy = false; errorText = error.localizedDescription }
                }
            }
        }
    }

    private func check() {
        guard let input = source else { return }
        let flag = CancelFlag(); cancel = flag
        busy = true; status = "Checking against the iOS port's rules…"; result = nil
        Task.detached(priority: .userInitiated) {
            do {
                let r = try IOSPortCompatibility.check(input, cancel: flag)
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("ios_port_check.md")
                try? r.markdown.write(to: file, atomically: true, encoding: .utf8)
                await MainActor.run { report = r; reportFile = file; busy = false }
            } catch {
                await MainActor.run { busy = false; errorText = flag.isSet ? "Cancelled." : error.localizedDescription }
            }
        }
    }

    private func makeReady() {
        guard let input = source else { return }
        let options = StudioProcessingSettings.options()
        let flag = CancelFlag(); cancel = flag
        busy = true; status = "Starting…"
        Task.detached(priority: .userInitiated) {
            do {
                let dir = try StudioStorage.makeExportDirectory()
                let r = try IOSPortCompatibility.makeReady(input, outputDirectory: dir, options: options, cancel: flag) { s in Task { @MainActor in status = s } }
                await MainActor.run { result = r; busy = false }
            } catch {
                await MainActor.run { busy = false; errorText = flag.isSet ? "Cancelled." : error.localizedDescription }
            }
        }
    }
}
