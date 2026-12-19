import Foundation

// Nested RPF -> YTD -> mip reduction -> replace -> rebuild (inner to outer) -> validate.
// Swift port of Tools/rpf_texture_pipeline.py (tested reference: Tests/test_rpf_texture_pipeline.py).
// The source archive is only ever read. All intermediate files live in one work directory that is
// deleted when the pipeline finishes. Unsupported or unparseable members are preserved byte-for-byte.

/// Independent structural check of a written archive (port of rpf7_engine.validate).
enum RPF7ArchiveValidator {
    static func validate(_ url: URL, allowSwappedMagic: Bool = true) -> [String] {
        let editor: RPF7ArchiveEditor
        do { editor = try RPF7ArchiveEditor(url: url, allowSwappedMagic: allowSwappedMagic) } catch { return ["parse: \(error.localizedDescription)"] }
        defer { editor.cleanup() }
        let size = ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.uint64Value ?? 0
        var issues = [String](), ranges = [(UInt64, UInt64, String)]()
        let probe = FileManager.default.temporaryDirectory.appendingPathComponent("RPFValidate-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: probe) }
        for n in editor.walk() where n.kind != .directory {
            guard case .archive(let off, let len)? = n.source else { issues.append("\(n.path): no archive source"); continue }
            if off % 512 != 0 { issues.append("\(n.path): offset not 512-aligned") }
            ranges.append((off, off + len, n.path))
            if n.kind == .resource {
                if len <= 16 { issues.append("\(n.path): resource truncated") }
                else if n.sizeField != RPF7ArchiveEditor.largeSentinel, UInt64(n.sizeField) != len { issues.append("\(n.path): resource size field mismatch") }
            } else if n.isCompressed, n.encrypted == 0 {
                // extract() inflates and checks the declared unpacked size.
                do { try editor.extract(n, to: probe); try? FileManager.default.removeItem(at: probe) }
                catch { issues.append("\(n.path): \(error.localizedDescription)") }
            }
        }
        ranges.sort { $0.0 < $1.0 }
        for (a, b) in zip(ranges, ranges.dropFirst()) where b.0 < a.1 { issues.append("overlap: \(a.2) and \(b.2)") }
        if let end = ranges.map(\.1).max(), end > size { issues.append("data beyond end of file") }
        return issues
    }
}

struct PipelineTexture: Identifiable {
    var id: String { "\(ytdPath)#\(index)" }
    let ytdPath: String, index: Int, name: String, format: String
    let width: Int, height: Int, mips: Int, bytes: Int
    /// nil = can be reduced at the chosen limit; otherwise the reason it will be preserved.
    let keepReason: String?
    let likelyNormalMap: Bool
}

struct PipelineYTD: Identifiable {
    var id: String { path }
    let path: String, storedBytes: Int
    let textures: [PipelineTexture]
    /// Set when the YTD could not be parsed; it is then preserved untouched.
    let parseError: String?
    /// Graphics memory declared by the RSC7 page flags (what the game allocates).
    var declaredGraphicsBytes = 0
}

struct PipelineArchiveInfo: Identifiable {
    var id: String { path }
    let path: String, magic: RPF7ArchiveEditor.MagicVariant, entries: Int
}

struct PipelineScan {
    var archives: [PipelineArchiveInfo] = []
    var ytds: [PipelineYTD] = []
    var skipped: [String] = []
}

struct PipelineYTDResult: Identifiable {
    var id: String { path }
    let path: String
    let entries: [TextureReductionEntry]
    let bytesBefore: Int, bytesAfter: Int
    let changed: Bool
    /// Graphics memory declared by the RSC7 page flags before / after (equal when unchanged).
    var declaredBefore = 0, declaredAfter = 0
}

struct PipelineReport {
    var scan = PipelineScan()
    var results: [PipelineYTDResult] = []
    var rebuilt: [String] = []
    var outputURL: URL?
    var inputBytes: Int64 = 0, outputBytes: Int64 = 0
    var outputMagic: RPF7ArchiveEditor.MagicVariant = .standard
    /// AWC members rebuilt by `AudioOptimizer` (path, bytes before, bytes after) and its notes.
    var audioChanged: [(path: String, before: Int, after: Int)] = []
    var audioNotes: [String] = []
    var reducedTextures: Int { results.reduce(0) { $0 + $1.entries.filter(\.reduced).count } }
    var textureBytesSaved: Int { results.reduce(0) { r, y in r + y.entries.filter(\.reduced).reduce(0) { $0 + $1.oldBytes - $1.newBytes } } }
    /// Declared graphics memory of every parsed dictionary, and how much the rebuilt ones no longer declare.
    var declaredGraphicsBefore: Int { scan.ytds.reduce(0) { $0 + $1.declaredGraphicsBytes } }
    var declaredGraphicsSaved: Int { results.filter(\.changed).reduce(0) { $0 + $1.declaredBefore - $1.declaredAfter } }
}

enum RPFTexturePipeline {
    struct Options {
        /// "7FPR" is GTA V's own header byte order (see RPF7ArchiveEditor.MagicVariant): opened by default.
        var allowSwappedMagic = true
        /// nil keeps the outer archive's magic variant. Inner archives always keep theirs.
        var outputMagic: RPF7ArchiveEditor.MagicVariant? = nil
        var policy = TextureReductionPolicy(maxEdge: 1024)
        /// ytd path -> texture indices to touch. nil = every eligible texture.
        var selection: [String: Set<Int>]? = nil
        /// Audio settings for AWC members (default: Original Quality = untouched).
        var audio = AudioSettings()
        /// Also reduce textures embedded in drawables, fragments and particle resources.
        var includeEmbedded = true
        /// Per-dictionary policy (graphics-memory budget, category limits); nil = `policy` for every dictionary.
        var policyFor: ((String, YTDDocument) -> TextureReductionPolicy)? = nil
    }
    /// Resource kinds whose embedded texture dictionaries are processed (see YTDDocument.embeddedTextureVersions).
    static let embeddedExtensions = [".ydr", ".ydd", ".yft", ".ypt"]
    typealias Progress = (String) -> Void
    static let maxDepth = 4

    private final class Context {
        let work: URL, options: Options, cancel: CancelFlag, progress: Progress
        var report = PipelineReport(), counter = 0
        init(work: URL, options: Options, cancel: CancelFlag, progress: @escaping Progress) {
            self.work = work; self.options = options; self.cancel = cancel; self.progress = progress
        }
        func tmp(_ name: String) -> URL { counter += 1; return work.appendingPathComponent("\(counter)-\(name)") }
        func check() throws { if cancel.isSet { throw RPF7ArchiveEditor.EditorError.cancelled } }
    }

    /// Read-only analysis: every archive (outer + nested) and every YTD with per-texture eligibility.
    static func scan(_ url: URL, options: Options, cancel: CancelFlag, progress: @escaping Progress) throws -> PipelineScan {
        try run(url, output: nil, options: options, cancel: cancel, progress: progress).scan
    }

    /// Builds the modified mod at `outputDirectory/<name>`. Nothing is written if no texture changes.
    static func optimize(_ url: URL, outputDirectory: URL, options: Options, cancel: CancelFlag, progress: @escaping Progress) throws -> PipelineReport {
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        let base = url.deletingPathExtension().lastPathComponent
        var out = outputDirectory.appendingPathComponent("\(base)_optimized.rpf")
        var i = 2
        while FileManager.default.fileExists(atPath: out.path) { out = outputDirectory.appendingPathComponent("\(base)_optimized_\(i).rpf"); i += 1 }
        return try run(url, output: out, options: options, cancel: cancel, progress: progress)
    }

    private static func run(_ url: URL, output: URL?, options: Options, cancel: CancelFlag, progress: @escaping Progress) throws -> PipelineReport {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("RPFPipeline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let ctx = Context(work: work, options: options, cancel: cancel, progress: progress)
        let before = try sha256(url)
        let target = output ?? work.appendingPathComponent("scan-only.rpf")
        let changed = try process(url, out: target, prefix: "", depth: 0, ctx: ctx, apply: output != nil)
        guard try sha256(url) == before else { throw RPF7ArchiveEditor.EditorError.invalid("The original archive changed during processing; output discarded.") }
        ctx.report.inputBytes = StudioFiles.size(url)
        if let output, changed {
            ctx.report.outputURL = output
            ctx.report.outputBytes = StudioFiles.size(output)
            ctx.report.outputMagic = options.outputMagic ?? ctx.report.scan.archives.first?.magic ?? .standard
        }
        return ctx.report
    }

    private static func process(_ src: URL, out: URL, prefix: String, depth: Int, ctx: Context, apply: Bool) throws -> Bool {
        try ctx.check()
        let editor = try RPF7ArchiveEditor(url: src, workDirectory: ctx.tmp("edit"), allowSwappedMagic: ctx.options.allowSwappedMagic)
        defer { editor.cleanup() }
        let label = prefix.isEmpty ? "/" : prefix
        ctx.report.scan.archives.append(PipelineArchiveInfo(path: label, magic: editor.magicVariant, entries: editor.walk().count))
        ctx.progress("Opened \(label)")
        var changed = false
        for node in editor.walk() where node.kind != .directory {
            try ctx.check()
            let full = prefix + node.path, lower = node.name.lowercased()
            if node.encrypted != 0 { if lower.hasSuffix(".ytd") || lower.hasSuffix(".rpf") { ctx.report.scan.skipped.append("\(full): encrypted member, preserved") }; continue }
            if lower.hasSuffix(".rpf"), node.kind == .binary {
                guard depth < maxDepth else { ctx.report.scan.skipped.append("\(full): nesting deeper than \(maxDepth), preserved"); continue }
                let inner = ctx.tmp(node.name)
                try editor.extract(node, to: inner)
                guard RPF7ArchiveEditor.diagnoseMagic(inner) != nil,
                      ctx.options.allowSwappedMagic || RPF7ArchiveEditor.diagnoseMagic(inner) == .standard else {
                    ctx.report.scan.skipped.append("\(full): not an editable unencrypted RPF7 (or 7FPR not allowed), preserved")
                    try? FileManager.default.removeItem(at: inner); continue
                }
                let innerOut = ctx.tmp("rebuilt-" + node.name)
                if try process(inner, out: innerOut, prefix: full + "/", depth: depth + 1, ctx: ctx, apply: apply) {
                    try editor.replace(node.path, with: innerOut); changed = true
                }
            } else if lower.hasSuffix(".ytd"), node.kind == .resource {
                if try handleYTD(node, path: full, editor: editor, ctx: ctx, apply: apply) { changed = true }
            } else if lower.hasSuffix(".awc"), node.kind == .binary, ctx.options.audio.enabled {
                if try handleAWC(node, path: full, editor: editor, ctx: ctx, apply: apply) { changed = true }
            } else if ctx.options.includeEmbedded, node.kind == .resource,
                      embeddedExtensions.contains(where: { lower.hasSuffix($0) }) {
                if try handleYTD(node, path: full, editor: editor, ctx: ctx, apply: apply, embedded: true) { changed = true }
            }
        }
        guard apply, changed else { return false }
        try ctx.check()
        ctx.progress("Rebuilding \(label)")
        try editor.rebuild(to: out, magic: depth == 0 ? ctx.options.outputMagic : nil) { _ in !ctx.cancel.isSet }
        let issues = RPF7ArchiveValidator.validate(out, allowSwappedMagic: true)
        guard issues.isEmpty else {
            try? FileManager.default.removeItem(at: out)
            throw RPF7ArchiveEditor.EditorError.invalid("Rebuilt archive \(label) failed validation: \(issues.prefix(3).joined(separator: "; ")). Nothing was exported.")
        }
        ctx.report.rebuilt.append(label)
        return true
    }

    /// Returns true if the YTD member was replaced in `editor`.
    private static func handleYTD(_ node: RPF7ArchiveEditor.Node, path: String, editor: RPF7ArchiveEditor, ctx: Context, apply: Bool, embedded: Bool = false) throws -> Bool {
        let file = ctx.tmp(node.name)
        try editor.extract(node, to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        ctx.progress("Parsing \(path)")
        // autoreleasepool keeps decoded previews from accumulating across YTDs.
        return try studioAutoreleasepool { () throws -> Bool in
            let doc: YTDDocument
            do { doc = try YTDDocument.open(url: file, data: try Data(contentsOf: file, options: .mappedIfSafe), allowEmbedded: embedded) }
            catch {
                // A drawable without embedded textures is normal: nothing to report, nothing changed.
                if embedded { return false }
                ctx.report.scan.ytds.append(PipelineYTD(path: path, storedBytes: Int(node.storedLength), textures: [], parseError: error.localizedDescription))
                return false
            }
            var policy = ctx.options.policyFor?(path, doc) ?? ctx.options.policy
            if let sel = ctx.options.selection { policy.skip = Set(doc.textures.map(\.id)).subtracting(sel[path] ?? []) }
            let plan = doc.planTextureReduction(policy: policy)
            var scanned = PipelineYTD(path: path, storedBytes: doc.originalFile.count, textures: plan.map { (t, d) -> PipelineTexture in
                var reason: String? = nil
                if case .keep(let r) = d { reason = r }
                return PipelineTexture(ytdPath: path, index: t.id, name: t.name, format: t.formatName, width: t.width, height: t.height,
                                       mips: t.mipLevels, bytes: t.data.count, keepReason: reason, likelyNormalMap: t.isLikelyNormalMap)
            }, parseError: nil)
            scanned.declaredGraphicsBytes = doc.declaredGraphicsBytes
            ctx.report.scan.ytds.append(scanned)
            let anyReduce = plan.contains { if case .reduce = $0.1 { return true }; return false }
            guard apply, anyReduce else {
                if apply {
                    ctx.report.results.append(PipelineYTDResult(path: path, entries: [], bytesBefore: doc.originalFile.count, bytesAfter: doc.originalFile.count, changed: false,
                                                                declaredBefore: doc.declaredGraphicsBytes, declaredAfter: doc.declaredGraphicsBytes))
                }
                return false
            }
            ctx.progress("Reducing textures in \(path)")
            // reduceTextures re-parses its output and checks every texture against the plan.
            let result = try doc.reduceTextures(policy: policy)
            let newFile = ctx.tmp("reduced-" + node.name)
            try result.data.write(to: newFile, options: .atomic)
            try editor.replace(node.path, with: newFile)
            ctx.report.results.append(PipelineYTDResult(path: path, entries: result.entries, bytesBefore: result.originalFileBytes,
                                                        bytesAfter: result.rebuiltFileBytes, changed: true,
                                                        declaredBefore: result.declaredGraphicsBefore, declaredAfter: result.declaredGraphicsAfter))
            return true
        }
    }

    /// Rebuilds one AWC member (unencrypted PC containers only); the member keeps its path and compression.
    private static func handleAWC(_ node: RPF7ArchiveEditor.Node, path: String, editor: RPF7ArchiveEditor, ctx: Context, apply: Bool) throws -> Bool {
        let file = ctx.tmp(node.name)
        try editor.extract(node, to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        _ = try MemoryGovernor.shared.waitUntilAdmitted(AudioOptimizer.memoryEstimate(bytes: Int(StudioFiles.size(file)), label: path), cancel: ctx.cancel)
        let data = try Data(contentsOf: file, options: .mappedIfSafe)
        let r = AudioOptimizer.optimize(data, name: path, settings: ctx.options.audio)
        ctx.report.audioNotes += r.notes
        guard apply, let out = r.data else { return false }
        let newFile = ctx.tmp("audio-" + node.name)
        try out.write(to: newFile, options: .atomic)
        try editor.replace(node.path, with: newFile)
        ctx.report.audioChanged.append((path, data.count, out.count))
        ctx.report.audioNotes += r.verification.map { "\(path): \($0)" }
        return true
    }

    static func sha256(_ url: URL) throws -> String { try StudioHash.sha256Hex(of: url) }
}
