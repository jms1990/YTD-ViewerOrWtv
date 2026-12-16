import SwiftUI
import Metal

extension YTDDocument {
    /// Repacks texture data and rewrites the RSC7 graphics flags, so the DECLARED size shrinks too.
    func compacted() throws -> Data {
        let order = textures.sorted { $0.data.count > $1.data.count }
        guard let first = order.first else { return originalFile }
        guard Set(textures.map(\.graphicsDataOffset)).count == textures.count else { throw YTDError("Shared texture storage; not repacked.") }
        var smallest = 0x2000
        while smallest < first.data.count { smallest <<= 1 }
        var best: (total: Int, flags: UInt32, offsets: [Int: Int])?
        for page in [smallest, smallest * 2, smallest * 4, smallest * 8] {
            var used: [Int] = [], spot: [Int: (page: Int, at: Int)] = [:]
            for t in order {
                let i = used.indices.first { ((used[$0] + 255) & ~255) + t.data.count <= page } ?? used.count
                if i == used.count { used.append(0) }
                let at = (used[i] + 255) & ~255
                spot[t.id] = (i, at); used[i] = at + t.data.count
            }
            let last = used.indices.min { used[$0] < used[$1] }!
            let base = page / 16, rem = used[last]
            var k = 0
            while base << k < rem { k += 1 }
            let full = k >= 4 ? used.count : used.count - 1
            guard full <= 127 else { continue }
            let total = full * page + (k < 4 ? base << k : 0)
            guard total < best?.total ?? Int.max else { continue }
            var flags = UInt32(base.trailingZeroBitCount - 9) | UInt32(full) << 17
            if k < 4 { flags |= 1 << UInt32(27 - k) }
            var offsets: [Int: Int] = [:]
            for (id, s) in spot {
                let slot = s.page == last ? used.count - 1 : (s.page > last ? s.page - 1 : s.page)
                offsets[id] = slot * page + s.at
            }
            best = (total, flags, offsets)
        }
        guard let pack = best else { throw YTDError("Too many pages to repack.") }
        let total = pack.total, offsets = pack.offsets
        let flags = pack.flags | (originalFile.prefix(16).suffix(4).reversed().reduce(UInt32(0)) { $0 << 8 | UInt32($1) } & 0xF000_0000)

        var out = Data(resourceData.prefix(systemSize))
        out.append(Data(count: total))
        for t in textures {
            let o = offsets[t.id]!
            out.replaceSubrange(systemSize + o ..< systemSize + o + t.data.count, with: t.data)
            var p = UInt64(0x6000_0000 + o).littleEndian
            withUnsafeBytes(of: &p) { out.replaceSubrange(t.metadataOffset + 0x70 ..< t.metadataOffset + 0x78, with: $0) }
        }
        var file = Data(originalFile.prefix(12))
        var f = flags.littleEndian
        withUnsafeBytes(of: &f) { file.append(contentsOf: $0) }
        file.append(try Self.deflateRaw(out))
        let check = try YTDDocument.open(url: sourceURL, data: file)
        guard check.textures.count == textures.count, zip(check.textures, textures).allSatisfy({ $0.data.starts(with: $1.data) }) else { throw YTDError("Repack validation failed.") }
        return file
    }
}

enum MemoryFit {
    struct Archive { let url: URL; let dir: URL }

    private static func files(_ root: URL, _ ext: String) -> [URL] {
        (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
            .filter { $0.pathExtension.lowercased() == ext && !$0.hasDirectoryPath }
            .map { $0.resolvingSymlinksInPath() }
    }

    /// Extracts every .rpf, including ones nested inside other archives. Parents come first.
    private static func unpack(_ folder: URL, into temp: URL, skipped: inout [String]) -> [Archive] {
        var queue = files(folder, "rpf"), done: [Archive] = []
        while !queue.isEmpty, done.count < 64 {
            let url = queue.removeFirst(), dir = temp.appendingPathComponent(UUID().uuidString)
            do {
                let reader = try RPF7ArchiveReader(url: url)
                for e in reader.entries where e.kind != .directory {
                    guard !e.path.split(separator: "/").contains("..") else { throw YTDError("Unsafe path in archive.") }
                    let out = dir.appendingPathComponent(e.path)
                    try FileManager.default.createDirectory(at: out.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try reader.extract(entryIndex: e.index, maximumBytes: 1 << 30).write(to: out)
                }
                done.append(Archive(url: url, dir: dir.resolvingSymlinksInPath()))
                queue += files(dir, "rpf")
            } catch { skipped.append("\(url.lastPathComponent): \(error.localizedDescription)") }
        }
        return done
    }

    /// Halves the largest reducible texture until the total fits. Returns a report.
    static func run(folder: URL, budget: Int, maxEdge: Int, minEdge: Int, resample: Bool, apply: Bool,
                    progress: @escaping @Sendable (Double) -> Void = { _ in }) throws -> String {
        var skipped: [String] = []
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("fit-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let archives = unpack(folder, into: temp, skipped: &skipped)
        let urls = ([folder] + archives.map(\.dir)).flatMap { files($0, "ytd") }
        var changed: [String] = []
        let docs = urls.compactMap { u -> YTDDocument? in
            do { return try YTDDocument.open(url: u, data: Data(contentsOf: u)) }
            catch { skipped.append("\(u.lastPathComponent): \(error.localizedDescription)"); return nil }
        }
        var caps = docs.map { d in Dictionary(uniqueKeysWithValues: d.textures.map { ($0.id, maxEdge) }) }
        func plan(_ i: Int) -> [(YTDTexture, TextureReduction.Decision)] {
            docs[i].planTextureReduction(policy: .init(maxEdge: maxEdge, minEdge: minEdge, caps: caps[i], resample: resample))
        }
        func size(_ t: YTDTexture, _ d: TextureReduction.Decision) -> Int {
            if case .reduce(let p) = d { return p.newBytes }; return t.data.count
        }
        while true {
            try Task.checkCancellation()
            var total = 0, best: (doc: Int, id: Int, edge: Int, bytes: Int)?
            for i in docs.indices {
                for (t, d) in plan(i) {
                    let now = size(t, d); total += now
                    var edge = max(t.width, t.height)
                    if case .reduce(let p) = d { edge = max(p.newWidth, p.newHeight) }
                    var next = caps[i]; next[t.id] = edge / 2
                    let trial = TextureReduction.decide(t, policy: .init(maxEdge: maxEdge, minEdge: minEdge, caps: next, resample: resample))
                    if edge / 2 >= minEdge, size(t, trial) < now {
                        // Normal maps count for a quarter, so color textures of similar size are reduced first.
                        let weight = t.isLikelyNormalMap ? now / 4 : now
                        if weight > (best?.bytes ?? 0) { best = (i, t.id, edge / 2, weight) }
                    }
                }
            }
            guard total > budget, let b = best else { break }
            caps[b.doc][b.id] = b.edge
        }
        var lines: [String] = [], before = 0, after = 0
        // Nothing is written until every texture is processed, so Cancel leaves files untouched.
        var pending: [(URL, Data)] = [], done = 0
        let work = max(1, docs.indices.reduce(0) { sum, i in
            sum + plan(i).filter { if case .reduce = $0.1 { return true }; return false }.count })
        struct Key: Hashable { let format: UInt32; let width: Int; let height: Int; let pixels: Data }
        var seen: [Key: String] = [:]
        for doc in docs {
            for t in doc.textures {
                let name = "\(doc.sourceURL.lastPathComponent)/\(t.name)"
                let key = Key(format: t.format, width: t.width, height: t.height, pixels: t.data)
                if let other = seen[key] { lines.append("Duplicate (kept): \(name) = \(other)") } else { seen[key] = name }
            }
        }
        for (i, doc) in docs.enumerated() {
            let changes = plan(i)
            let old = doc.textures.reduce(0) { $0 + $1.data.count }
            before += old
            try Task.checkCancellation()
            let new = changes.reduce(0) { $0 + size($1.0, $1.1) }
            let count = changes.filter { if case .reduce = $0.1 { return true }; return false }.count
            lines.append(String(format: "%@: %.1f → %.1f MB, %d changed, %d untouched", doc.sourceURL.lastPathComponent,
                                Double(old) / 1_048_576, Double(new) / 1_048_576, count, changes.count - count))
            for t in doc.textures where TextureReduction.layout(for: t.format) == nil {
                lines.append("Unsupported, preserved: \(doc.sourceURL.lastPathComponent)/\(t.name) (unknown format \(String(format: "0x%08X", t.format)))")
            }
            after += changes.reduce(0) { $0 + size($1.0, $1.1) }
            for (t, d) in changes { if case .reduce(let p) = d {
                lines.append("\(doc.sourceURL.lastPathComponent)/\(t.name) \(t.formatName) \(t.width)×\(t.height) → \(p.newWidth)×\(p.newHeight)\(p.resample ? " (re-encoded, lossy)" : "")")
            } }
            if apply, changes.contains(where: { if case .reduce = $0.1 { return true }; return false }) {
                let r = try doc.reduceTextures(policy: .init(maxEdge: maxEdge, minEdge: minEdge, caps: caps[i], resample: resample)) {
                    done += 1; progress(Double(done) / Double(work))
                }
                pending.append((doc.sourceURL, try YTDDocument.open(url: doc.sourceURL, data: r.data).compacted()))
            }
        }
        try Task.checkCancellation()
        for (url, data) in pending {
            try data.write(to: url, options: .atomic)
            changed.append(url.path)
        }
        // Rebuild changed archives, deepest first, so parents pick up rebuilt children.
        for archive in archives.reversed() where changed.contains(where: { $0.hasPrefix(archive.dir.path + "/") }) {
            let prefix = archive.dir.path + "/"
            let members = (FileManager.default.enumerator(at: archive.dir, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? [])
                .map { $0.resolvingSymlinksInPath() }.filter { !$0.hasDirectoryPath }
                .map { RPF7WriteFile(path: String($0.path.dropFirst(prefix.count)), sourceURL: $0) }
            let output = temp.appendingPathComponent(UUID().uuidString + ".rpf")
            try RPF7ArchiveWriter.write(files: members, to: output)
            _ = try RPF7ArchiveReader(url: output)
            _ = try FileManager.default.replaceItemAt(archive.url, withItemAt: output)
            changed.append(archive.url.path)
        }
        let head = "\(apply ? "Applied" : "Preview"): estimated texture data \(before >> 20) → \(after >> 20) MB (budget \(budget >> 20) MB), \(before > 0 ? (before - after) * 100 / before : 0)% smaller\(after > budget ? " — STILL OVER" : ""). \(docs.count) YTD(s). \(archives.count) RPF archive(s) opened."
        return ([head] + lines + skipped.map { "Skipped " + $0 }).joined(separator: "\n")
    }
}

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
enum BlockResampler {
    /// Halves BC4 (channels: 1) or BC5 (channels: 2). Each channel is an independent 8-byte block.
    static func halveChannels(_ data: Data, width: Int, height: Int, channels: Int) -> Data {
        let src = [UInt8](data), w = width / 2, h = height / 2
        func table(_ a: Int, _ b: Int) -> [Int] {
            a > b ? [a, b] + (1...6).map { ((7 - $0) * a + $0 * b) / 7 }
                  : [a, b] + (1...4).map { ((5 - $0) * a + $0 * b) / 5 } + [0, 255]
        }
        var planes = [[Int]](repeating: [Int](repeating: 0, count: width * height), count: channels)
        for c in 0..<channels {
            for by in 0..<height / 4 {
                for bx in 0..<width / 4 {
                    let p = (by * (width / 4) + bx) * channels * 8 + c * 8
                    let values = table(Int(src[p]), Int(src[p + 1]))
                    let index = (0..<6).reduce(0) { $0 | Int(src[p + 2 + $1]) << (8 * $1) }
                    for i in 0..<16 { planes[c][(by * 4 + i / 4) * width + bx * 4 + i % 4] = values[(index >> (3 * i)) & 7] }
                }
            }
        }
        var out = [UInt8]()
        for by in 0..<h / 4 {
            for bx in 0..<w / 4 {
                for c in 0..<channels {
                    let block: [Int] = (0..<16).map { i in
                        let o = (by * 4 + i / 4) * 2 * width + (bx * 4 + i % 4) * 2
                        return (planes[c][o] + planes[c][o + 1] + planes[c][o + width] + planes[c][o + width + 1] + 2) / 4
                    }
                    let hi = block.max()!, lo = block.min()!, values = table(hi, lo)
                    var index = 0
                    if hi > lo { for i in 0..<16 { index |= (0..<8).min { abs(values[$0] - block[i]) < abs(values[$1] - block[i]) }! << (3 * i) } }
                    out += [UInt8(hi), UInt8(lo)] + (0..<6).map { UInt8(truncatingIfNeeded: index >> (8 * $0)) }
                }
            }
        }
        return Data(out)
    }

    static func halve(_ data: Data, width: Int, height: Int, bc3: Bool) -> Data {
        let src = [UInt8](data), size = bc3 ? 16 : 8
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        func rgb(_ c: Int) -> [Int] { [(c >> 11) * 255 / 31, ((c >> 5) & 63) * 255 / 63, (c & 31) * 255 / 31, 255] }
        func mix(_ a: [Int], _ b: [Int], _ x: Int, _ y: Int) -> [Int] { [0, 1, 2, 3].map { (a[$0] * x + b[$0] * y) / (x + y) } }
        func colors(_ c0: Int, _ c1: Int, _ four: Bool) -> [[Int]] {
            let a = rgb(c0), b = rgb(c1)
            return four ? [a, b, mix(a, b, 2, 1), mix(a, b, 1, 2)] : [a, b, mix(a, b, 1, 1), [0, 0, 0, 0]]
        }
        func alphas(_ a: Int, _ b: Int) -> [Int] {
            a > b ? [a, b] + (1...6).map { ((7 - $0) * a + $0 * b) / 7 }
                  : [a, b] + (1...4).map { ((5 - $0) * a + $0 * b) / 5 } + [0, 255]
        }
        func bits(_ from: Int, _ count: Int) -> Int { (0..<count).reduce(0) { $0 | Int(src[from + $1]) << (8 * $1) } }
        for by in 0..<height / 4 {
            for bx in 0..<width / 4 {
                let p = (by * (width / 4) + bx) * size, c = p + size - 8
                let c0 = bits(c, 2), c1 = bits(c + 2, 2), index = bits(c + 4, 4)
                let palette = colors(c0, c1, bc3 || c0 > c1)
                let alpha = bc3 ? alphas(Int(src[p]), Int(src[p + 1])) : []
                let alphaIndex = bc3 ? bits(p + 2, 6) : 0
                for i in 0..<16 {
                    var v = palette[(index >> (2 * i)) & 3]
                    if bc3 { v[3] = alpha[(alphaIndex >> (3 * i)) & 7] }
                    let o = ((by * 4 + i / 4) * width + bx * 4 + i % 4) * 4
                    for n in 0..<4 { rgba[o + n] = UInt8(v[n]) }
                }
            }
        }
        let w = width / 2, h = height / 2
        var out = [UInt8]()
        out.reserveCapacity(w / 4 * h / 4 * size)
        func put(_ value: Int, _ count: Int) { for i in 0..<count { out.append(UInt8(truncatingIfNeeded: value >> (8 * i))) } }
        func distance(_ a: [Int], _ b: [Int]) -> Int {
            var total = 0
            for i in 0..<3 { let d: Int = a[i] - b[i]; total += d * d }
            return total
        }
        func pack(_ v: [Int]) -> Int { (v[0] >> 3) << 11 | (v[1] >> 2) << 5 | v[2] >> 3 }
        for by in 0..<h / 4 {
            for bx in 0..<w / 4 {
                let block: [[Int]] = (0..<16).map { i in
                    let x = (bx * 4 + i % 4) * 2, y = (by * 4 + i / 4) * 2
                    let four = [(0, 0), (1, 0), (0, 1), (1, 1)].map { ((y + $0.1) * width + x + $0.0) * 4 }
                    // Weight colour by alpha so transparent pixels don't darken edges.
                    let weight = four.reduce(0) { $0 + Int(rgba[$1 + 3]) + 1 }
                    var v = [0, 1, 2].map { n in four.reduce(0) { $0 + Int(rgba[$1 + n]) * (Int(rgba[$1 + 3]) + 1) } / weight }
                    v.append(four.reduce(0) { $0 + Int(rgba[$1 + 3]) } / 4)
                    return v
                }
                if bc3 {
                    let a = block.map { $0[3] }, hi = a.max()!, lo = a.min()!
                    let table = alphas(hi, lo)
                    var index = 0
                    if hi > lo { for i in 0..<16 { index |= (0..<8).min { abs(table[$0] - a[i]) < abs(table[$1] - a[i]) }! << (3 * i) } }
                    put(hi, 1); put(lo, 1); put(index, 6)
                }
                let clear = !bc3 && block.contains { $0[3] < 128 }
                let solid = block.filter { bc3 || $0[3] >= 128 }
                var ends = (solid.first ?? [0, 0, 0, 255], solid.first ?? [0, 0, 0, 255])
                for a in solid { for b in solid where distance(a, b) > distance(ends.0, ends.1) { ends = (a, b) } }
                var c0 = pack(ends.0), c1 = pack(ends.1)
                if clear ? c0 > c1 : c0 < c1 { swap(&c0, &c1) }
                let palette = colors(c0, c1, bc3 || c0 > c1)
                let choices = bc3 || c0 > c1 ? 4 : 3
                var index = 0
                for i in 0..<16 {
                    let pick = clear && block[i][3] < 128 ? 3 : (0..<choices).min { distance(palette[$0], block[i]) < distance(palette[$1], block[i]) }!
                    index |= pick << (2 * i)
                }
                put(c0, 2); put(c1, 2); put(index, 4)
            }
        }
        return Data(out)
    }
}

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
