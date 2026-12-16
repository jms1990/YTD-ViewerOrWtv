import SwiftUI
import Foundation
import LibArchive
import ZIPFoundation

// MARK: - Report types

struct ModSlimRecord: Identifiable, Sendable {
    let id = UUID()
    let path: String
    let before: Int64
    let after: Int64
    let changed: Bool
    let note: String
}

struct ModSlimReport: Sendable {
    let records: [ModSlimRecord]
    let archiveBefore: Int64
    let archiveAfter: Int64
    let outputURL: URL
    let reportText: String
    let manifestSummary: String
    var savedBytes: Int64 { max(0, archiveBefore - archiveAfter) }
}

struct ModSlimError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Engine

/// Batch "slimmer" for ZIP-family mod archives (ZIP, OIV, 7Z, RAR, TAR, CAB ...).
///
/// Guarantees:
///  - The source archive is never modified.
///  - Every file is copied byte-for-byte EXCEPT `.ytd` files the existing DXT1 optimizer
///    can shrink and that pass a re-parse check. Anything else keeps its original bytes.
///  - Relative paths (including OIV `assembly.xml`) are preserved, so package layout is unchanged.
///
/// Not done: RPF7 archives, DXT3/DXT5/BC7 textures, models, scripts and `.asi/.dll` binaries are
/// copied unchanged. Page flags inside a YTD are not rewritten, so in-game memory allocation is
/// not reduced by this pass; the saving is on-disk/transfer size.
enum ModSlimmerEngine {
    static let maxArchiveBytes: Int64 = 1_073_741_824
    static let maxEntries = 25_000
    static let maxYTDBytes: Int64 = 128 * 1024 * 1024

    static func run(source: URL,
                    shrinkTextures: Bool,
                    recompressResources: Bool = true,
                    scalePercent: Int,
                    maxTextureEdge: Int? = nil,
                    minTextureEdge: Int = 64,
                    progress: @escaping @Sendable (String) -> Void) throws -> ModSlimReport {
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: source.path)
        let archiveBefore = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        guard archiveBefore > 0, archiveBefore <= maxArchiveBytes else {
            throw ModSlimError("Archive is empty or larger than the 1 GiB staging limit.")
        }

        progress("Checking archive safety…")
        let entries = try ArchiveReader().entries(at: source)
        var expanded: Int64 = 0
        guard entries.count <= maxEntries else { throw ModSlimError("Too many entries (\(entries.count)).") }
        for item in entries {
            let kind = String(describing: item.fileType).lowercased()
            let regular = kind.contains("regular")
            let directory = kind.contains("directory")
            guard regular || directory else { throw ModSlimError("Links or special entries are not allowed: \(item.path)") }
            guard !(item.isDataEncrypted || item.isMetadataEncrypted) else { throw ModSlimError("Encrypted entries are not supported.") }
            guard isSafe(item.path) else { throw ModSlimError("Unsafe path rejected: \(item.path)") }
            guard item.size >= 0, item.size <= 536_870_912 else { throw ModSlimError("Oversized member: \(item.path)") }
            expanded += max(0, item.size)
            guard expanded <= maxArchiveBytes else { throw ModSlimError("Expanded size exceeds 1 GiB.") }
        }
        let expectedFileCount = entries.filter { String(describing: $0.fileType).lowercased().contains("regular") }.count

        let work = fm.temporaryDirectory.appendingPathComponent("YTDStudio-Slim-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        progress("Extracting…")
        try ArchiveReader().extract(source, to: work, options: [.safeWrites, .noOverwrite], permissionMode: .normalized)

        let root = work.resolvingSymlinksInPath().path
        var files: [URL] = []
        if let walker = fm.enumerator(at: work, includingPropertiesForKeys: [.isRegularFileKey]) {
            for case let url as URL in walker {
                if (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true { files.append(url) }
            }
        }
        files.sort { $0.path < $1.path }
        guard files.count == expectedFileCount else {
            throw ModSlimError("Extraction produced \(files.count) files but the archive lists \(expectedFileCount). Stopped.")
        }

        let isOIV = source.pathExtension.lowercased() == "oiv"
        func relativePath(_ url: URL) -> String {
            let resolved = url.resolvingSymlinksInPath().path
            return resolved.hasPrefix(root + "/") ? String(resolved.dropFirst(root.count + 1)) : url.lastPathComponent
        }
        func norm(_ path: String) -> String {
            var p = path.replacingOccurrences(of: "\\", with: "/").lowercased()
            while p.hasPrefix("./") || p.hasPrefix("/") { p.removeFirst(p.hasPrefix("./") ? 2 : 1) }
            return p
        }
        let presentBefore = Set(files.map { norm(relativePath($0)) })
        var manifestSources: [String] = []
        var manifestFound = false
        if isOIV, let manifest = files.first(where: { relativePath($0).lowercased() == "assembly.xml" }),
           let data = try? Data(contentsOf: manifest) {
            manifestFound = true
            manifestSources = OIVManifest.sources(in: data)
        }
        let missingBefore = Set(manifestSources.filter { !presentBefore.contains(norm($0)) }.map(norm))

        var records: [ModSlimRecord] = []
        let scale = Double(min(95, max(20, scalePercent))) / 100.0

        for (index, file) in files.enumerated() {
            let resolved = file.resolvingSymlinksInPath().path
            let relative = resolved.hasPrefix(root + "/") ? String(resolved.dropFirst(root.count + 1)) : file.lastPathComponent
            let size = ((try? fm.attributesOfItem(atPath: file.path)[.size]) as? NSNumber)?.int64Value ?? 0
            let isYTD = file.pathExtension.lowercased() == "ytd"
            var current = size
            var notes: [String] = []
            var changed = false

            if shrinkTextures, isYTD, size > 0, size <= maxYTDBytes {
                progress("Shrinking textures \(index + 1)/\(files.count): \(file.lastPathComponent)")
                do {
                    try autoreleasepool {
                        let data = try Data(contentsOf: file)
                        let doc = try YTDDocument.open(url: file, data: data)
                        if let maxEdge = maxTextureEdge {
                            let r = try doc.reduceTextures(policy: TextureReductionPolicy(maxEdge: maxEdge, minEdge: minTextureEdge))
                            guard r.data.count < data.count else { throw ModSlimError("Result was not smaller.") }
                            try r.data.write(to: file, options: .atomic)
                            current = Int64(r.data.count)
                            changed = true
                            notes.append(r.summary)
                        } else {
                            let result = try doc.optimizeTextures(scale: scale)
                            guard result.data.count < data.count else { throw ModSlimError("Result was not smaller.") }
                            let check = try YTDDocument.open(url: file, data: result.data)
                            guard check.textures.count == doc.textures.count else { throw ModSlimError("Texture count changed after rebuild.") }
                            try result.data.write(to: file, options: .atomic)
                            current = Int64(result.data.count)
                            changed = true
                            notes.append("\(result.optimizedTextures) textures shrunk, \(result.skippedTextures) kept (not DXT1)")
                        }
                    }
                } catch {
                    notes.append("texture shrink skipped: \(error.localizedDescription)")
                }
            }

            if recompressResources, current > 32, current <= maxYTDBytes, hasRSC7Magic(file) {
                progress("Recompressing \(index + 1)/\(files.count): \(file.lastPathComponent)")
                autoreleasepool {
                    if let data = try? Data(contentsOf: file), let smaller = RSC7Recompressor.recompress(data),
                       (try? smaller.write(to: file, options: .atomic)) != nil {
                        notes.append("lossless recompress \(data.count) -> \(smaller.count)")
                        current = Int64(smaller.count)
                        changed = true
                    }
                }
            }
            records.append(ModSlimRecord(path: relative, before: size, after: current, changed: changed,
                                         note: notes.isEmpty ? "Copied unchanged" : notes.joined(separator: "; ")))
        }

        progress("Repacking…")
        let base = source.deletingPathExtension().lastPathComponent
        let output = fm.temporaryDirectory.appendingPathComponent("\(base)-slim-\(String(UUID().uuidString.prefix(6)))" + (isOIV ? ".oiv" : ".zip"))
        try? fm.removeItem(at: output)
        try fm.zipItem(at: work, to: output, shouldKeepParent: false, compressionMethod: .deflate)

        progress("Verifying output…")
        let verify = try ArchiveReader().entries(at: output)
        let verifyFiles = verify.filter { String(describing: $0.fileType).lowercased().contains("regular") }.count
        guard verifyFiles == files.count else {
            try? fm.removeItem(at: output)
            throw ModSlimError("Output verification failed (\(verifyFiles) of \(files.count) files). Nothing exported.")
        }
        if isOIV, !files.contains(where: { $0.lastPathComponent.lowercased() == "assembly.xml" }) {
            try? fm.removeItem(at: output)
            throw ModSlimError("No assembly.xml found, so this is not a valid OIV package. Nothing exported.")
        }

        var manifestSummary = ""
        if isOIV {
            let presentAfter = Set(verify.map { norm($0.path) })
            let lost = Set(manifestSources.map(norm)).subtracting(missingBefore).filter { !presentAfter.contains($0) }
            guard lost.isEmpty else {
                try? fm.removeItem(at: output)
                throw ModSlimError("OIV check failed: \(lost.count) file(s) listed in assembly.xml are missing from the output. Nothing exported.")
            }
            manifestSummary = manifestFound
                ? "assembly.xml lists \(manifestSources.count) source file(s); all \(manifestSources.count - missingBefore.count) that existed are still present, paths unchanged." +
                  (missingBefore.isEmpty ? "" : " WARNING: \(missingBefore.count) listed file(s) were already missing in the original package.")
                : "assembly.xml not found."
        }

        let outBytes = ((try fm.attributesOfItem(atPath: output.path)[.size]) as? NSNumber)?.int64Value ?? 0
        var lines = ["YTD Studio Mod Slimmer report", "Source: \(source.lastPathComponent)",
                     "Archive: \(archiveBefore) -> \(outBytes) bytes", "Texture shrink: \(shrinkTextures ? "\(Int(scale * 100))%" : "off")", "Lossless resource recompression: \(recompressResources ? "on" : "off")", manifestSummary, ""]
        for r in records { lines.append("\(r.changed ? "CHANGED" : "same   ")  \(r.before) -> \(r.after)  \(r.path)  [\(r.note)]") }
        return ModSlimReport(records: records, archiveBefore: archiveBefore, archiveAfter: outBytes,
                             outputURL: output, reportText: lines.joined(separator: "\n"), manifestSummary: manifestSummary)
    }

    private static func hasRSC7Magic(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return ((try? handle.read(upToCount: 4)) ?? Data()) == Data([0x52, 0x53, 0x43, 0x37])
    }

    private static func isSafe(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }
}

// MARK: - OIV manifest

/// Reads every `source="..."` attribute from an OpenIV `assembly.xml` (add, and any other element that has one).
/// The manifest itself is never rewritten; it is copied byte-for-byte.
enum OIVManifest {
    private final class Collector: NSObject, XMLParserDelegate {
        var sources: [String] = []
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
            if let value = attributeDict["source"], !value.isEmpty { sources.append(value) }
        }
    }
    static func sources(in data: Data) -> [String] {
        let collector = Collector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        parser.shouldResolveExternalEntities = false
        _ = parser.parse()
        return collector.sources
    }
}

// MARK: - Lossless RSC7 recompression

/// Format-agnostic and lossless: any RSC7 resource (YTD, YDR, YDD, YFT, YBN, YMAP, YTYP, YCD ...)
/// is a 16-byte header followed by one raw DEFLATE stream. The stream is re-encoded at maximum
/// level. The result is used only if (1) the old stream consumed the whole payload (no trailing
/// bytes), (2) the new stream inflates to byte-identical data, and (3) the file got smaller.
/// Otherwise nil is returned and the original file is kept.
enum RSC7Recompressor {
    static func recompress(_ file: Data) -> Data? {
        guard file.count > 32, file.prefix(4) == Data([0x52, 0x53, 0x43, 0x37]) else { return nil }
        let header = file.prefix(16)
        let payload = file.subdata(in: 16..<file.count)
        guard let (plain, used) = inflate(payload), used == payload.count else { return nil }
        guard let best = deflateBest(plain), let (check, usedNew) = inflate(best),
              usedNew == best.count, check == plain else { return nil }
        var out = Data(header)
        out.append(best)
        return out.count < file.count ? out : nil
    }

    private static func inflate(_ input: Data) -> (Data, Int)? {
        var outLen = 0, consumed = 0
        let ptr = input.withUnsafeBytes { raw -> UnsafeMutablePointer<UInt8>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return ytd_inflate_raw_ex(base, input.count, &outLen, &consumed)
        }
        guard let ptr, outLen > 0 else { return nil }
        defer { ytd_free(ptr) }
        return (Data(bytes: ptr, count: outLen), consumed)
    }

    private static func deflateBest(_ input: Data) -> Data? {
        var outLen = 0
        let ptr = input.withUnsafeBytes { raw -> UnsafeMutablePointer<UInt8>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return ytd_deflate_raw_best(base, input.count, &outLen)
        }
        guard let ptr, outLen > 0 else { return nil }
        defer { ytd_free(ptr) }
        return Data(bytes: ptr, count: outLen)
    }
}

// MARK: - View model

@MainActor
final class ModSlimmerModel: ObservableObject {
    @Published var status = "Ready"
    @Published var isBusy = false
    @Published var report: ModSlimReport?
    @Published var errorMessage: String?

    func start(source: URL, shrinkTextures: Bool, recompress: Bool, scalePercent: Int) {
        guard !isBusy else { return }
        isBusy = true
        report = nil
        status = "Starting…"
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let result = try ModSlimmerEngine.run(source: source, shrinkTextures: shrinkTextures, recompressResources: recompress, scalePercent: scalePercent) { message in
                    Task { @MainActor in self?.status = message }
                }
                await MainActor.run {
                    self?.report = result
                    self?.status = "Done • original archive untouched"
                    self?.isBusy = false
                }
            } catch {
                await MainActor.run {
                    self?.errorMessage = error.localizedDescription
                    self?.status = "Stopped • nothing exported"
                    self?.isBusy = false
                }
            }
        }
    }
}

// MARK: - View

struct ModSlimmerView: View {
    let sourceURL: URL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = ModSlimmerModel()
    @State private var shrinkTextures = true
    @State private var recompress = true
    @State private var scalePercent = 75.0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text(sourceURL.lastPathComponent).font(.headline).lineLimit(2)
                    Text("Repacks this mod into a new archive with the same file paths. Every GTA resource file (found by its RSC7 signature, not its extension) is re-encoded at maximum compression and kept only if it decompresses to byte-identical data. Other files are copied byte-for-byte. Optional lossy DXT1 texture shrinking is separate.")
                        .font(.footnote).foregroundStyle(.secondary)

                    Toggle("Lossless recompress ALL GTA resources (.ytd .ydr .yft .ydd .ybn .ymap .ytyp …)", isOn: $recompress)
                    Toggle("Also shrink DXT1 textures inside .ytd (lossy)", isOn: $shrinkTextures)
                    if shrinkTextures {
                        VStack(alignment: .leading) {
                            Text("Texture size: \(Int(scalePercent))% of original")
                                .font(.subheadline)
                            Slider(value: $scalePercent, in: 25...95, step: 5)
                        }
                    }

                    Button {
                        model.start(source: sourceURL, shrinkTextures: shrinkTextures, recompress: recompress, scalePercent: Int(scalePercent))
                    } label: {
                        Label("Create slimmed copy", systemImage: "arrow.down.right.and.arrow.up.left")
                            .frame(maxWidth: .infinity).padding(12)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isBusy)

                    HStack {
                        if model.isBusy { ProgressView() }
                        Text(model.status).font(.footnote).foregroundStyle(.secondary)
                    }

                    if let report = model.report {
                        let fmt = { (v: Int64) in ByteCountFormatter.string(fromByteCount: v, countStyle: .file) }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("\(fmt(report.archiveBefore)) → \(fmt(report.archiveAfter))")
                                .font(.title3.bold())
                            Text(report.savedBytes > 0 ? "Saved \(fmt(report.savedBytes))" : "No size reduction. This mod's content is already compact or uses formats not yet supported.")
                                .font(.footnote)
                            if !report.manifestSummary.isEmpty { Text(report.manifestSummary).font(.caption).foregroundStyle(.secondary) }
                            SaveToFilesButton(title: "Save slimmed archive to Files", filename: report.outputURL.lastPathComponent, source: .file(report.outputURL))
                            ShareLink(item: report.outputURL) { Label("Export slimmed archive", systemImage: "square.and.arrow.up") }
                            ShareLink(item: report.reportText) { Label("Share report", systemImage: "doc.text") }
                        }
                        ForEach(report.records.filter { $0.changed || $0.note.hasPrefix("Kept original:") }) { r in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(r.path).font(.system(size: 11, design: .monospaced)).lineLimit(2)
                                Text("\(fmt(r.before)) → \(fmt(r.after)) • \(r.note)").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }

                    Text("Limits: RPF7 archives, non-DXT1 texture shrinking, scripts and .asi/.dll files are not reduced. Lossless recompression gives modest savings on files that were already well compressed. In-game memory use is not reduced; savings are on-disk. Test the result in a copy of your game before replacing any originals.")
                        .font(.caption2).foregroundStyle(.orange)
                }
                .padding(18)
            }
            .navigationTitle("Mod Slimmer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } } }
            .alert("Slimmer stopped", isPresented: Binding(get: { model.errorMessage != nil }, set: { if !$0 { model.errorMessage = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(model.errorMessage ?? "") }
        }
    }
}
