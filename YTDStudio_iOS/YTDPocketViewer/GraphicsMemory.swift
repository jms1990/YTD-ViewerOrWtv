import SwiftUI
import Metal

struct MemoryFitView: View {
    let folder: URL
    @AppStorage("fitBudget") private var budget = 0.0
    @AppStorage("fitReserve") private var reserve = 128.0
    @AppStorage("fitMax") private var maxPower = 11.0
    @AppStorage("fitMin") private var minPower = 7.0
    @AppStorage("fitResample") private var resample = true
    @State private var report = ""
    @State private var busy = false
    @State private var fraction = 0.0
    @State private var job: Task<Void, Never>?
    private let ram = Double(ProcessInfo.processInfo.physicalMemory >> 20)
    private var recommended: Double { min(max(ram / 8, 128), 2048) }
    private var limit: Double { budget > 0 ? budget : recommended }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("RAM \(Int(ram)) MB · Metal working set \((MTLCreateSystemDefaultDevice()?.recommendedMaxWorkingSetSize ?? 0) >> 20) MB. iOS does not expose GTA’s budget; this is an estimate. If GTA reports a limit, set it here.")
                HStack {
                    Button("Quality") { maxPower = 12; minPower = 9 }
                    Button("Balanced") { maxPower = 11; minPower = 7 }
                    Button("Saver") { maxPower = 9; minPower = 6 }
                    Button("Reset") { budget = 0; reserve = 128; maxPower = 11; minPower = 7 }
                }.buttonStyle(.bordered)
                Text("Budget \(Int(limit)) MB")
                Slider(value: Binding(get: { limit }, set: { budget = $0 }), in: 16...2048, step: 8)
                Text("Safety reserve \(Int(reserve)) MB")
                Slider(value: $reserve, in: 0...512, step: 8)
                Text("Max texture \(1 << Int(maxPower)) px")
                Slider(value: $maxPower, in: 8...12, step: 1)
                Text("Min texture \(1 << Int(minPower)) px")
                Slider(value: $minPower, in: 6...9, step: 1)
                Toggle("Resize textures without mipmaps (lossy)", isOn: $resample)
                HStack {
                    Button("Preview") { run(false) }
                    Button("Apply to working copy") { run(true) }
                }.buttonStyle(.borderedProminent).disabled(busy)
                if busy {
                    ProgressView(value: fraction)
                    Button("Cancel", role: .cancel) { job?.cancel() }
                }
                Text(report).font(.footnote.monospaced())
            }.padding()
        }.navigationTitle("Graphics Memory")
    }

    private func run(_ apply: Bool) {
        busy = true
        let bytes = Int(max(limit - reserve, 8)) << 20, lossy = resample, hi = 1 << Int(maxPower), lo = 1 << Int(minPower), dir = folder
        fraction = 0
        let bar = $fraction
        let worker = Task.detached { () -> String in
            do {
                return try MemoryFit.run(folder: dir, budget: bytes, maxEdge: hi, minEdge: lo, resample: lossy, apply: apply,
                                         progress: { value in Task { @MainActor in bar.wrappedValue = value } })
            } catch is CancellationError { return "Cancelled. No files were changed." }
            catch { return "Failed: \(error.localizedDescription)" }
        }
        job = Task {
            report = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            busy = false
        }
    }
}

/// Halves a single-level DXT1/DXT5 texture: decode, 2×2 average, re-encode. Lossy.
// BlockResampler moved to BlockResampler.swift (Foundation-only, runtime-tested).

/// Fits one .ytd or .rpf picked from Files. Works on a copy; the original is never touched.
struct SingleFileFitView: View {
    @State private var copy: URL?
    @State private var message = ""

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Button("Choose .ytd or .rpf") {
                    ModDocumentPicker.present(multiple: false) { urls in
                        Task { @MainActor in load(urls.first) }
                    }
                }.buttonStyle(.borderedProminent)
                Text(message)
                if let copy {
                    NavigationLink("Fit to memory budget") { MemoryFitView(folder: copy.deletingLastPathComponent()) }
                    SaveToFilesButton(title: "Save working copy (after Apply)", filename: copy.lastPathComponent, source: .file(copy))
                }
            }.padding()
        }.navigationTitle("Fit One File")
    }

    private func load(_ source: URL?) {
        guard let source else { return }
        let ext = source.pathExtension.lowercased()
        guard ext == "ytd" || ext == "rpf" else { message = "Pick a .ytd or .rpf file."; return }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("single-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let target = dir.appendingPathComponent(source.deletingPathExtension().lastPathComponent + "-optimized." + ext)
            try FileManager.default.copyItem(at: source, to: target)
            copy = target; message = source.lastPathComponent
        } catch { message = error.localizedDescription }
    }
}
