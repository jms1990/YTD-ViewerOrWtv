import Foundation

// Fit-to-budget texture reduction for a folder of mod files (used by MemoryFitView). Foundation-only so it is
// compiled into the engine tests.

extension YTDDocument {
    /// Repacks texture data and rewrites the RSC7 graphics flags, so the DECLARED size shrinks too.
    /// reduceTextures already does this; this keeps the old entry point, using the tested packer.
    func compacted() throws -> Data { try repackedWithoutChanges() ?? originalFile }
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
    /// Memory: dictionaries are opened ONE AT A TIME (mapped, released after use). Planning works on a small
    /// per-texture table of candidate sizes; applying reopens each file, writes its result to a staging file on
    /// disk and releases it, so peak memory is one dictionary, not the whole mod. Nothing replaces an original
    /// until every file was processed (Cancel leaves files untouched).
    static func run(folder: URL, budget: Int, maxEdge: Int, minEdge: Int, resample: Bool, apply: Bool,
                    progress: @escaping @Sendable (Double) -> Void = { _ in }) throws -> String {
        var skipped: [String] = []
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent("fit-" + UUID().uuidString)
        try fm.createDirectory(at: temp, withIntermediateDirectories: true)
        ActiveWorkRegistry.shared.add(temp)
        defer { try? fm.removeItem(at: temp); ActiveWorkRegistry.shared.remove(temp) }
        let job = StudioJob("Fit to memory budget")
        defer { job.finish() }
        try job.begin("Inspecting archive")
        let archives = unpack(folder, into: temp, skipped: &skipped)
        let urls = ([folder] + archives.map(\.dir)).flatMap { files($0, "ytd") }
        func open(_ u: URL) throws -> YTDDocument {
            if let h = RSC7Header.read(url: u) { _ = try MemoryGovernor.shared.waitUntilAdmitted(.resource(inflatedBytes: h.virtualSize)) }
            return try YTDDocument.open(url: u, data: Data(contentsOf: u, options: .mappedIfSafe))
        }
        // Per texture: the sizes it can take (cap → bytes, effective edge), computed once per file.
        struct Step { let cap: Int; let bytes: Int; let edge: Int }
        struct Tex { let file: Int; let id: Int; let normal: Bool; let steps: [Step] }
        func size(_ t: YTDTexture, _ d: TextureReduction.Decision) -> Int { if case .reduce(let p) = d { return p.newBytes }; return t.data.count }
        try job.begin("Measuring original runtime cost")
        var table: [Tex] = [], usable: [URL] = []
        var duplicateLines: [String] = []
        var seen: [String: String] = [:]
        for u in urls {
            try Task.checkCancellation()
            do {
                let doc = try open(u)
                let fi = usable.count; usable.append(u)
                try studioAutoreleasepool {
                    for t in doc.textures {
                        var steps: [Step] = []
                        var cap = maxEdge
                        while steps.count < 16 {
                            let d = TextureReduction.decide(t, policy: .init(maxEdge: maxEdge, minEdge: minEdge, caps: [t.id: cap], resample: resample))
                            var edge = max(t.width, t.height)
                            if case .reduce(let p) = d { edge = max(p.newWidth, p.newHeight) }
                            let b = size(t, d)
                            if let last = steps.last, b >= last.bytes { break }
                            steps.append(Step(cap: cap, bytes: b, edge: edge))
                            guard edge / 2 >= minEdge else { break }
                            cap = edge / 2
                        }
                        table.append(Tex(file: fi, id: t.id, normal: t.isLikelyNormalMap, steps: steps))
                        let key = "\(t.format)-\(t.width)-\(t.height)-" + StudioHash.sha256Hex(t.data)
                        let name = "\(u.lastPathComponent)/\(t.name)"
                        if let other = seen[key] { duplicateLines.append("Duplicate (kept): \(name) = \(other)") } else { seen[key] = name }
                    }
                }
            } catch { skipped.append("\(u.lastPathComponent): \(error.localizedDescription)") }
        }
        try job.begin("Planning optimization")
        var at = [Int](repeating: 0, count: table.count)
        while true {
            try Task.checkCancellation()
            let total = table.indices.reduce(0) { $0 + table[$1].steps[at[$1]].bytes }
            guard total > budget else { break }
            // Normal maps count for a quarter, so color textures of similar size are reduced first.
            var best: (i: Int, w: Int)?
            for i in table.indices where at[i] + 1 < table[i].steps.count {
                let now = table[i].steps[at[i]].bytes, w = table[i].normal ? now / 4 : now
                if w > (best?.w ?? 0) { best = (i, w) }
            }
            guard let b = best else { break }
            at[b.i] += 1
        }
        var caps = [[Int: Int]](repeating: [:], count: usable.count)
        for i in table.indices { caps[table[i].file][table[i].id] = table[i].steps[at[i]].cap }
        try job.begin("Processing textures")
        var lines: [String] = [], before = 0, after = 0
        var pending: [(original: URL, staged: URL)] = [], done = 0
        let work = max(1, table.indices.filter { at[$0] > 0 }.count)
        var changed: [String] = []
        for (i, u) in usable.enumerated() {
            try Task.checkCancellation()
            try studioAutoreleasepool {
                let doc = try open(u)
                let changes = doc.planTextureReduction(policy: .init(maxEdge: maxEdge, minEdge: minEdge, caps: caps[i], resample: resample))
                let old = doc.textures.reduce(0) { $0 + $1.data.count }
                before += old
                let new = changes.reduce(0) { $0 + size($1.0, $1.1) }
                let count = changes.filter { if case .reduce = $0.1 { return true }; return false }.count
                lines.append(String(format: "%@: %.1f → %.1f MB, %d changed, %d untouched", u.lastPathComponent,
                                    Double(old) / 1_048_576, Double(new) / 1_048_576, count, changes.count - count))
                for t in doc.textures where TextureReduction.layout(for: t.format) == nil {
                    lines.append("Unsupported, preserved: \(u.lastPathComponent)/\(t.name) (unknown format \(String(format: "0x%08X", t.format)))")
                }
                after += new
                for (t, d) in changes { if case .reduce(let p) = d {
                    lines.append("\(u.lastPathComponent)/\(t.name) \(t.formatName) \(t.width)×\(t.height) → \(p.newWidth)×\(p.newHeight)\(p.resample ? " (re-encoded, lossy)" : "")")
                } }
                if apply, count > 0 {
                    let r = try doc.reduceTextures(policy: .init(maxEdge: maxEdge, minEdge: minEdge, caps: caps[i], resample: resample)) {
                        done += 1; progress(min(1, Double(done) / Double(work)))
                    }
                    // Validated by a full re-parse, then written to a staging file (not kept in memory).
                    let out = try YTDDocument.open(url: u, data: r.data).compacted()
                    let stagedURL = temp.appendingPathComponent("staged-\(i).ytd")
                    try out.write(to: stagedURL, options: .atomic)
                    pending.append((u, stagedURL))
                }
            }
        }
        lines += duplicateLines
        try Task.checkCancellation()
        try job.begin("Rebuilding resources")
        for p in pending {
            try StudioFiles.replace(p.original, with: p.staged)
            changed.append(p.original.path)
        }
        let docsCount = usable.count
        // Rebuild changed archives, deepest first, so parents pick up rebuilt children.
        for archive in archives.reversed() where changed.contains(where: { $0.hasPrefix(archive.dir.path + "/") }) {
            let prefix = archive.dir.path + "/"
            let members = (FileManager.default.enumerator(at: archive.dir, includingPropertiesForKeys: [.isRegularFileKey])?.allObjects as? [URL] ?? [])
                .map { $0.resolvingSymlinksInPath() }.filter { !$0.hasDirectoryPath }
                .map { RPF7WriteFile(path: String($0.path.dropFirst(prefix.count)), sourceURL: $0) }
            let output = temp.appendingPathComponent(UUID().uuidString + ".rpf")
            try RPF7ArchiveWriter.write(files: members, to: output)
            _ = try RPF7ArchiveReader(url: output)
            try StudioFiles.replace(archive.url, with: output)
            changed.append(archive.url.path)
        }
        let head = "\(apply ? "Applied" : "Preview"): estimated texture data \(before >> 20) → \(after >> 20) MB (budget \(budget >> 20) MB), \(before > 0 ? (before - after) * 100 / before : 0)% smaller\(after > budget ? " — STILL OVER" : ""). \(docsCount) YTD(s). \(archives.count) RPF archive(s) opened."
        return ([head] + lines + skipped.map { "Skipped " + $0 }).joined(separator: "\n")
    }
}
