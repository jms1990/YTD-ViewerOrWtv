import SwiftUI
import UIKit

/// YTD Studio's own memory (measured), the memory controller's state and settings, how the previous run ended
/// (from the diagnostics journal), crash / JetsamEvent report reading, and an exportable diagnostics report.
/// It never shows another app's memory: the GTA V port's memory is in the port's own log.
struct DiagnosticsView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot = MemoryGovernor.shared.sample()
    @State private var policy = MemoryGovernor.shared.policy
    @State private var previous = StudioDiagnostics.shared.previousRun()
    @State private var crash: CrashReportAnalysis?
    @State private var reportFile: URL?
    @State private var errorText: String?
    private let timer = Timer.publish(every: 2, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            List {
                Section {
                    row("Device RAM", MemoryGovernor.mb(snapshot.physicalRAM))
                    row("YTD Studio is using (footprint)", snapshot.footprint.map(MemoryGovernor.mb) ?? "Not measured")
                    row("YTD Studio can still allocate", snapshot.availableToProcess.map(MemoryGovernor.mb) ?? "Not measured")
                    row("Per-process limit (footprint + available)", snapshot.impliedLimit.map(MemoryGovernor.mb) ?? "Not measured")
                    row("Peak this run", MemoryGovernor.shared.peakFootprint > 0 ? MemoryGovernor.mb(MemoryGovernor.shared.peakFootprint) : "Not measured")
                    row("Kept free (headroom)", snapshot.impliedLimit.map { MemoryGovernor.mb(policy.headroom(limit: $0)) } ?? "Not measured")
                    row("State", MemoryGovernor.shared.state(for: snapshot).rawValue)
                    row("Running jobs", "\(MemoryGovernor.shared.runningJobs)")
                    row("Memory warnings this run", "\(MemoryGovernor.shared.warnings)")
                } header: { Text("YTD Studio's memory") } footer: {
                    Text("Measured with \(snapshot.source.isEmpty ? "no supported API on this system" : snapshot.source). This is YTD Studio's own process only; the GTA V port's memory and its GPU allocations are not visible to other apps.")
                }
                Section {
                    VStack(alignment: .leading) {
                        Text("Keep free: \(Int(policy.headroomFraction * 100)) % of the limit").font(.footnote)
                        Slider(value: $policy.headroomFraction, in: 0.05...0.40, step: 0.01)
                    }
                    Stepper("At least \(policy.minimumHeadroomMB) MB", value: $policy.minimumHeadroomMB, in: 50...1024, step: 25).font(.footnote)
                    Button("Reset to starting values") { policy = MemoryPolicy() }.font(.footnote)
                } header: { Text("Memory controller") } footer: {
                    Text("Work waits (safe pause) when it would leave less than this free, and runs one job at a time with smaller buffers in Caution, Low memory and Recovery. These are starting values derived from this device's limit, not a fixed margin; the journal records real usage so they can be tuned.")
                }
                .onChange(of: policy) { p in MemoryGovernor.shared.policy = p; p.save() }
                if let previous {
                    Section("Previous run") {
                        Label(previous.summary, systemImage: previous.endedCleanly ? "checkmark.circle" : "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(previous.endedCleanly ? Color.primary : Color.orange)
                        if let e = previous.unfinishedExport { Text("Unfinished export: \(e). Its file stays in the Storage Manager.").font(.caption) }
                    }
                }
                Section {
                    Button { importReport() } label: { Label("Read a crash or JetsamEvent report (.ips)", systemImage: "doc.text.magnifyingglass") }
                    if let crash {
                        Text(crash.kind.rawValue).font(.footnote.bold())
                        Text(crash.summary).font(.caption)
                    }
                } header: { Text("Crash reports") } footer: {
                    Text("Settings › Privacy & Security › Analytics & Improvements › Analytics Data: share a YTDPocketViewer-… or JetsamEvent-… file to Files, then pick it here. Only what the report states is shown.")
                }
                Section {
                    Button("Write diagnostics report") { writeReport() }
                    if let reportFile { ShareLink(item: reportFile) { Label("Share report", systemImage: "square.and.arrow.up") } }
                }
            }
            .navigationTitle("Memory & diagnostics").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onReceive(timer) { _ in snapshot = MemoryGovernor.shared.sample() }
            .alert("Diagnostics", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK", role: .cancel) { errorText = nil }
            } message: { Text(errorText ?? "") }
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        LabeledContent(label) { Text(value).font(.footnote.monospacedDigit()) }.font(.footnote)
    }

    private func importReport() {
        ModDocumentPicker.present(folder: false, multiple: false) { urls in
            guard let url = urls.first else { return }
            let ok = url.startAccessingSecurityScopedResource(); defer { if ok { url.stopAccessingSecurityScopedResource() } }
            guard StudioFiles.size(url) < 16 << 20, let data = try? Data(contentsOf: url) else { errorText = "That file couldn't be read (or is over 16 MB)."; return }
            crash = CrashReportParser.parse(String(decoding: data, as: UTF8.self))
        }
    }

    private func writeReport() {
        var s = StudioDiagnostics.shared.report()
        if let crash { s = "Crash report: \(crash.kind.rawValue) — \(crash.summary)\n\n" + s }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("YTDStudio-diagnostics.txt")
        do { try s.write(to: file, atomically: true, encoding: .utf8); reportFile = file } catch { errorText = error.localizedDescription }
    }
}
