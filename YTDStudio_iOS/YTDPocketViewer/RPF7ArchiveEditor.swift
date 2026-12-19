import Foundation

/// Editable RPF7 archive model (unencrypted NONE/OPEN TOCs only). Mirrors Tools/rpf7_engine.py,
/// which is the tested reference implementation. Streams all member data through FileHandle in
/// 1 MiB chunks; untouched members are copied byte-for-byte with only their offset rewritten.
/// AES/NG TOCs are refused. Per-file-encrypted members are preserved raw and never decrypted.
final class RPF7ArchiveEditor {
    enum EditorError: LocalizedError {
        case invalid(String), unsupported(String), cancelled
        var errorDescription: String? {
            switch self { case .invalid(let s), .unsupported(let s): return s; case .cancelled: return "Operation cancelled." }
        }
    }
    enum Kind { case directory, binary, resource }
    /// `swapped` = bytes "7FPR": the integer 0x52504637 stored little-endian. Correction (Session 11): this
    /// is the byte order of GTA V's own archives. CodeWalker (MIT, RpfFile.cs: "GTAV should be 0x52504637")
    /// and the GTA V iOS port's loader (MIT, NativeAssets.m) both require it. `standard` = bytes "RPF7",
    /// which those tools refuse. The case names are kept for compatibility; the app opts in by default
    /// (UniversalModEngine / RPFTexturePipeline options). The full TOC is still validated strictly.
    enum MagicVariant: String { case standard, swapped }
    static let magicStandard: UInt32 = 0x3746_5052   // bytes 52 50 46 37 "RPF7"
    static let magicSwapped: UInt32 = 0x5250_4637    // bytes 37 46 50 52 "7FPR"
    /// Returns .standard / .swapped when the archive parses strictly, nil when it is not editable.
    static func diagnoseMagic(_ url: URL) -> MagicVariant? {
        (try? RPF7ArchiveEditor(url: url, allowSwappedMagic: true))?.magicVariant
    }
    enum Source {
        case archive(offset: UInt64, length: UInt64)
        case file(url: URL, length: UInt64)
    }

    final class Node: Identifiable {
        var name: String
        let kind: Kind
        var children: [Node] = []
        weak var parent: Node?
        var sizeField: UInt32 = 0          // binary: compressed size (0 = stored); resource: 24-bit size / 0xFFFFFF sentinel
        var unpacked: UInt32 = 0
        var encrypted: UInt32 = 0
        var systemFlags: UInt32 = 0
        var graphicsFlags: UInt32 = 0
        var storedLength: UInt64 = 0
        var source: Source?
        var headerOverride: Data?
        var plannedOffset: UInt64 = 0
        var plannedChildIndex: UInt32 = 0
        var id: ObjectIdentifier { ObjectIdentifier(self) }
        init(_ name: String, _ kind: Kind) { self.name = name; self.kind = kind }
        var isCompressed: Bool { kind == .binary && sizeField != 0 }
        var path: String {
            var parts = [String](); var n: Node? = self
            while let c = n, c.parent != nil { parts.append(c.name); n = c.parent }
            return parts.reversed().joined(separator: "/")
        }
    }

    static let chunk = 1_048_576
    static let largeSentinel: UInt32 = 0xFF_FFFF
    /// DEFLATE goes through the in-memory C helper, so compression is capped to keep RAM bounded.
    static let maxCompressInput: UInt64 = 64 * 1024 * 1024

    let url: URL
    private(set) var root = Node("", .directory)
    private(set) var tocMarker: UInt32 = 0
    private(set) var magicVariant: MagicVariant = .standard
    let allowSwappedMagic: Bool
    private var dataStart: UInt64 = 0
    private let workDirectory: URL
    private var staged = [URL]()

    init(url: URL, workDirectory: URL? = nil, allowSwappedMagic: Bool = false) throws {
        self.url = url
        self.allowSwappedMagic = allowSwappedMagic
        self.workDirectory = workDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("RPF7Edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.workDirectory, withIntermediateDirectories: true)
        do { try parse() } catch { cleanup(); throw error }
    }
    deinit { cleanup() }
    func cleanup() { try? FileManager.default.removeItem(at: workDirectory) }

    // MARK: Parsing
    private func parse() throws {
        #if os(iOS) || os(macOS)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #endif
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        let fileSize = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        guard let header = try handle.read(upToCount: 16), header.count == 16 else { throw EditorError.invalid("Not an RPF7 archive.") }
        switch header.le32(0) {
        case Self.magicStandard: magicVariant = .standard
        case Self.magicSwapped:
            guard allowSwappedMagic else { throw EditorError.unsupported("Header reads \"7FPR\" (GTA V's own byte order). This caller did not enable it; the original is not modified.") }
            magicVariant = .swapped
        default: throw EditorError.invalid("Not an RPF7 archive.")
        }
        let count = Int(header.le32(4)); let namesInfo = header.le32(8); let marker = header.le32(12)
        if marker == 0x0FFF_FFF9 || marker == 0x0FEF_FFFF { throw EditorError.unsupported("Encrypted (AES/NG) RPF7 TOCs cannot be edited.") }
        guard marker == 0 || marker == 0x4E45_504F else { throw EditorError.unsupported(String(format: "Unknown TOC marker 0x%08X.", marker)) }
        guard count > 0, count <= 2_000_000 else { throw EditorError.invalid("Invalid entry count.") }
        let namesLength = Int(namesInfo & 0x0FFF_FFFF); let shift = Int((namesInfo >> 28) & 7)
        let tocEnd = UInt64(16 + count * 16 + namesLength)
        guard tocEnd <= fileSize else { throw EditorError.invalid("TOC extends beyond the archive.") }
        guard let toc = try handle.read(upToCount: count * 16), toc.count == count * 16,
              let names = try handle.read(upToCount: namesLength), names.count == namesLength else { throw EditorError.invalid("Truncated TOC.") }
        tocMarker = marker; dataStart = (tocEnd + 511) & ~UInt64(511)
        guard dataStart <= fileSize else { throw EditorError.invalid("Data region outside archive.") }

        func name(at o: Int) throws -> String {
            guard o >= 0, o < names.count, let end = names[o...].firstIndex(of: 0), let s = String(data: names[o..<end], encoding: .utf8) else { throw EditorError.invalid("Bad name table entry.") }
            return s
        }
        var raw = [(Node, Int, Int)](); raw.reserveCapacity(count)
        for i in 0..<count {
            let p = i * 16
            let first = toc.le32(p), second = toc.le32(p + 4)
            if second == 0x7FFF_FF00 {
                let ci = Int(toc.le32(p + 8)), cc = Int(toc.le32(p + 12))
                guard ci <= count, cc <= count - ci else { throw EditorError.invalid("Directory child range invalid.") }
                raw.append((Node(try name(at: Int(first)), .directory), ci, cc)); continue
            }
            let nodeName = try name(at: Int(toc.le16(p)) << shift)
            let size = toc.le24(p + 2), ob = toc.le24(p + 5)
            let offset = UInt64(ob & 0x7F_FFFF) * 512
            let node: Node
            if ob & 0x80_0000 != 0 {
                node = Node(nodeName, .resource)
                node.systemFlags = toc.le32(p + 8); node.graphicsFlags = toc.le32(p + 12); node.sizeField = size
                var real = UInt64(size)
                if size == Self.largeSentinel {
                    guard offset + 16 <= fileSize else { throw EditorError.invalid("Large-resource sentinel outside archive.") }
                    try handle.seek(toOffset: offset)
                    guard let b = try handle.read(upToCount: 16), b.count == 16 else { throw EditorError.invalid("Truncated large resource.") }
                    real = UInt64(b[7]) | UInt64(b[14]) << 8 | UInt64(b[5]) << 16 | UInt64(b[2]) << 24
                }
                node.storedLength = real
            } else {
                node = Node(nodeName, .binary)
                node.unpacked = toc.le32(p + 8); node.encrypted = toc.le32(p + 12)
                guard node.encrypted <= 1 else { throw EditorError.invalid("Unknown per-file encryption value.") }
                node.sizeField = size; node.storedLength = size == 0 ? UInt64(node.unpacked) : UInt64(size)
            }
            guard offset >= dataStart, offset + node.storedLength <= fileSize else { throw EditorError.invalid("Entry \"\(nodeName)\" data range outside archive.") }
            node.source = .archive(offset: offset, length: node.storedLength)
            raw.append((node, 0, 0))
        }
        guard raw[0].0.kind == .directory else { throw EditorError.invalid("Root is not a directory.") }
        var seen = Set<Int>()
        func visit(_ i: Int, _ parent: Node?, _ depth: Int) throws -> Node {
            guard depth <= 128, !seen.contains(i) else { throw EditorError.invalid("Directory cycle, duplicate reference or excessive depth.") }
            seen.insert(i)
            let (node, ci, cc) = raw[i]
            node.parent = parent
            if node.kind == .directory { for c in ci..<(ci + cc) { node.children.append(try visit(c, node, depth + 1)) } }
            return node
        }
        root = try visit(0, nil, 0)
        guard seen.count == count else { throw EditorError.invalid("\(count - seen.count) entries are unreachable from the root; refusing to edit because they would be lost.") }
    }

    // MARK: Browsing
    func walk(_ node: Node? = nil) -> [Node] {
        var out = [Node]()
        for c in (node ?? root).children { out.append(c); if c.kind == .directory { out += walk(c) } }
        return out
    }
    func find(_ path: String) -> Node? {
        var node = root
        for part in path.split(separator: "/") {
            guard let next = node.children.first(where: { $0.name.caseInsensitiveCompare(String(part)) == .orderedSame }) else { return nil }
            node = next
        }
        return node
    }
    func files(withExtension ext: String) -> [Node] {
        walk().filter { $0.kind != .directory && $0.name.lowercased().hasSuffix(ext.lowercased()) }
    }

    // MARK: Streaming helpers
    private func stream(_ source: Source, _ body: (Data) throws -> Void) throws {
        let (fileURL, offset, length): (URL, UInt64, UInt64)
        switch source {
        case .archive(let o, let l): (fileURL, offset, length) = (url, o, l)
        case .file(let u, let l): (fileURL, offset, length) = (u, 0, l)
        }
        let h = try FileHandle(forReadingFrom: fileURL); defer { try? h.close() }
        try h.seek(toOffset: offset)
        var left = length
        while left > 0 {
            guard let d = try h.read(upToCount: Int(min(UInt64(Self.chunk), left))), !d.isEmpty else { throw EditorError.invalid("Source truncated while reading.") }
            left -= UInt64(d.count); try body(d)
        }
    }

    // MARK: Extraction
    func extract(_ node: Node, to destination: URL, maximumBytes: UInt64 = .max) throws {
        guard node.kind != .directory, let source = node.source else { throw EditorError.invalid("Not a file.") }
        guard node.encrypted == 0 else { throw EditorError.unsupported("Member is encrypted; refusing.") }
        let fm = FileManager.default
        let part = destination.appendingPathExtension("part")
        try? fm.removeItem(at: part)
        guard fm.createFile(atPath: part.path, contents: nil) else { throw EditorError.invalid("Cannot create output file.") }
        do {
            let out = try FileHandle(forWritingTo: part); defer { try? out.close() }
            switch node.kind {
            case .resource:
                guard node.storedLength > 16 else { throw EditorError.invalid("Resource truncated.") }
                let version = ((node.systemFlags >> 28) << 4) | (node.graphicsFlags >> 28)
                var header = Data("RSC7".utf8)
                for v in [version, node.systemFlags, node.graphicsFlags] { withUnsafeBytes(of: v.littleEndian) { header.append(contentsOf: $0) } }
                try out.write(contentsOf: header)
                var first = true
                try stream(source) { d in try out.write(contentsOf: first ? d.dropFirst(16) : d); first = false }
            case .binary where node.isCompressed:
                guard UInt64(node.unpacked) <= maximumBytes else { throw EditorError.invalid("Member exceeds the open limit.") }
                // The C helper inflates in memory; the member's compressed size is <16 MiB (24-bit field).
                var packed = Data(); try stream(source) { packed.append($0) }
                var len = 0
                let ptr = packed.withUnsafeBytes { r -> UnsafeMutablePointer<UInt8>? in
                    guard let b = r.bindMemory(to: UInt8.self).baseAddress else { return nil }
                    return ytd_inflate_raw(b, packed.count, &len)
                }
                guard let ptr else { throw EditorError.invalid("Corrupt DEFLATE data in \(node.path).") }
                defer { ytd_free(ptr) }
                guard UInt64(len) == UInt64(node.unpacked) else { throw EditorError.invalid("Inflate size mismatch for \(node.path).") }
                try out.write(contentsOf: Data(bytes: ptr, count: len))
            default:
                try stream(source) { try out.write(contentsOf: $0) }
            }
            try out.synchronize()
        } catch { try? fm.removeItem(at: part); throw error }
        try? fm.removeItem(at: destination)
        try fm.moveItem(at: part, to: destination)
    }

    /// Extracts a directory tree. Names are validated against traversal before anything is written.
    @discardableResult
    func extractDirectory(_ node: Node? = nil, to folder: URL, progress: ((Double) -> Bool)? = nil) throws -> Int {
        let base = node ?? root
        let all = walk(base).filter { $0.kind == .binary || $0.kind == .resource }
        let basePrefix = base.path.isEmpty ? "" : base.path + "/"
        let baseResolved = folder.standardizedFileURL.path + "/"
        var written = 0
        for (i, n) in walk(base).enumerated() {
            let rel = String(n.path.dropFirst(basePrefix.count))
            guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.contains("\0"), !rel.split(separator: "/").contains("..") else { throw EditorError.invalid("Unsafe path in archive: \(n.path)") }
            let dest = folder.appendingPathComponent(rel)
            guard dest.standardizedFileURL.path.hasPrefix(baseResolved) else { throw EditorError.invalid("Unsafe path in archive: \(n.path)") }
            if n.kind == .directory { try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true); continue }
            if n.encrypted != 0 { continue }
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try extract(n, to: dest)
            written += 1
            if let progress, !progress(Double(i + 1) / Double(max(1, all.count))) { throw EditorError.cancelled }
        }
        return written
    }

    // MARK: Editing
    private func stage(_ node: Node, from src: URL, compress: Bool) throws {
        let size = (try FileManager.default.attributesOfItem(atPath: src.path)[.size] as? NSNumber)?.uint64Value ?? 0
        guard size > 0 else { throw EditorError.invalid("Empty files cannot be stored.") }
        if node.kind == .resource {
            let h = try FileHandle(forReadingFrom: src); defer { try? h.close() }
            guard let head = try h.read(upToCount: 16), head.count == 16, head.starts(with: Data("RSC7".utf8)) else { throw EditorError.invalid("Resource replacement must be an RSC7 file.") }
            let version = head.le32(4), sys = head.le32(8), gfx = head.le32(12)
            guard version == ((sys >> 28) << 4) | (gfx >> 28) else { throw EditorError.invalid("RSC7 header version does not match its page flags.") }
            guard size <= UInt64(UInt32.max) else { throw EditorError.invalid("Resource too large.") }
            node.systemFlags = sys; node.graphicsFlags = gfx; node.storedLength = size; node.encrypted = 0; node.headerOverride = nil
            if size >= UInt64(Self.largeSentinel) {
                var hh = head
                for (idx, sh) in [(7, 0), (14, 8), (5, 16), (2, 24)] { hh[idx] = UInt8(truncatingIfNeeded: size >> UInt64(sh)) }
                node.headerOverride = hh; node.sizeField = Self.largeSentinel
            } else { node.sizeField = UInt32(size) }
            node.source = .file(url: src, length: size); return
        }
        guard size <= UInt64(UInt32.max) else { throw EditorError.invalid("Binary too large.") }
        node.unpacked = UInt32(size); node.encrypted = 0
        if compress, size <= Self.maxCompressInput {
            let input = try Data(contentsOf: src, options: [.mappedIfSafe])
            var outLen = 0
            let ptr = input.withUnsafeBytes { r -> UnsafeMutablePointer<UInt8>? in
                guard let b = r.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return ytd_deflate_raw_best(b, input.count, &outLen)
            }
            if let ptr {
                defer { ytd_free(ptr) }
                if outLen > 0, UInt64(outLen) < size, UInt32(outLen) < Self.largeSentinel {
                    let stagedURL = workDirectory.appendingPathComponent(UUID().uuidString)
                    try Data(bytes: ptr, count: outLen).write(to: stagedURL); staged.append(stagedURL)
                    node.sizeField = UInt32(outLen); node.storedLength = UInt64(outLen)
                    node.source = .file(url: stagedURL, length: UInt64(outLen)); return
                }
            }
        }
        node.sizeField = 0; node.storedLength = size; node.source = .file(url: src, length: size)
    }
    private func isRSC7(_ url: URL) throws -> Bool {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        return (try h.read(upToCount: 4)) == Data("RSC7".utf8)
    }

    /// Replaces a file's contents. Keeps the entry's kind (binary/resource) and compression mode unless overridden.
    func replace(_ path: String, with src: URL, compress: Bool? = nil) throws {
        guard let node = find(path), node.kind != .directory else { throw EditorError.invalid("No such file: \(path)") }
        guard (node.kind == .resource) == (try isRSC7(src)) else { throw EditorError.invalid("Resource/binary type mismatch; refusing to change the entry type.") }
        try stage(node, from: src, compress: compress ?? node.isCompressed)
    }
    func insert(_ path: String, from src: URL, compress: Bool = false) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.hasPrefix("/"), !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.contains("\\") || $0.contains("\0") }) else { throw EditorError.invalid("Unsafe path: \(path)") }
        var node = root
        for part in parts.dropLast() {
            if let next = node.children.first(where: { $0.name.caseInsensitiveCompare(part) == .orderedSame }) {
                guard next.kind == .directory else { throw EditorError.invalid("\"\(part)\" is a file, not a directory.") }
                node = next
            } else { let d = Node(part, .directory); d.parent = node; node.children.append(d); node = d }
        }
        guard !node.children.contains(where: { $0.name.caseInsensitiveCompare(parts.last!) == .orderedSame }) else { throw EditorError.invalid("Already exists: \(path) (use replace).") }
        let file = Node(parts.last!, try isRSC7(src) ? .resource : .binary); file.parent = node
        try stage(file, from: src, compress: compress)
        node.children.append(file)
    }
    func delete(_ path: String, recursive: Bool = false) throws {
        guard let node = find(path), node !== root, let parent = node.parent else { throw EditorError.invalid("Nothing to delete at \(path).") }
        if node.kind == .directory, !node.children.isEmpty, !recursive { throw EditorError.invalid("Directory is not empty.") }
        parent.children.removeAll { $0 === node }
    }

    // MARK: Rebuild
    /// Writes a new archive to `output` (never the source, never overwriting). `progress` returns false to cancel.
    /// `magic`: nil keeps the source archive's variant.
    func rebuild(to output: URL, magic: MagicVariant? = nil, progress: ((Double) -> Bool)? = nil) throws {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: output.path) else { throw EditorError.invalid("Output already exists; choose a new filename.") }
        guard output.standardizedFileURL != url.standardizedFileURL else { throw EditorError.invalid("Output must differ from the source archive.") }
        var order = [root], queue = [root], qi = 0
        while qi < queue.count {
            let d = queue[qi]; qi += 1
            d.plannedChildIndex = UInt32(order.count)
            for c in d.children { order.append(c); if c.kind == .directory { queue.append(c) } }
        }
        guard order.count <= 2_000_000 else { throw EditorError.invalid("Too many entries.") }
        let names = Set(order.map(\.name)).sorted { a, b in a.isEmpty ? !b.isEmpty : (b.isEmpty ? false : a < b) }
        var table = Data(), offsets = [String: Int](), shift = -1
        for s in 0...7 {
            let a = 1 << s; table = Data(); offsets = [:]; var ok = true
            for n in names {
                if table.count % a != 0 { table.append(Data(repeating: 0, count: a - table.count % a)) }
                if table.count / a > 0xFFFF { ok = false; break }
                offsets[n] = table.count; table.append(contentsOf: n.utf8); table.append(0)
            }
            if ok { shift = s; break }
        }
        guard shift >= 0 else { throw EditorError.invalid("Name table cannot be represented.") }
        let dataBegin = (UInt64(16 + order.count * 16 + table.count) + 511) & ~UInt64(511)
        var cursor = dataBegin
        for n in order where n.kind != .directory {
            guard cursor / 512 <= 0x7F_FFFF else { throw EditorError.invalid("Archive exceeds the 4 GiB RPF7 addressing range.") }
            n.plannedOffset = cursor; cursor = (cursor + n.storedLength + 511) & ~UInt64(511)
        }
        var toc = Data(((magic ?? magicVariant) == .standard ? "RPF7" : "7FPR").utf8)
        toc.putU32(UInt32(order.count)); toc.putU32(UInt32(table.count) | UInt32(shift) << 28); toc.putU32(tocMarker)
        for n in order {
            if n.kind == .directory {
                toc.putU32(UInt32(offsets[n.name]!)); toc.putU32(0x7FFF_FF00); toc.putU32(n.plannedChildIndex); toc.putU32(UInt32(n.children.count))
            } else {
                let block = UInt32(n.plannedOffset / 512)
                toc.putU16(UInt16(offsets[n.name]! >> shift)); toc.putU24(n.sizeField)
                if n.kind == .resource { toc.putU24(block | 0x80_0000); toc.putU32(n.systemFlags); toc.putU32(n.graphicsFlags) }
                else { toc.putU24(block); toc.putU32(n.unpacked); toc.putU32(n.encrypted) }
            }
        }
        toc.append(table)
        let staging = output.appendingPathExtension("building-\(UUID().uuidString)")
        guard fm.createFile(atPath: staging.path, contents: nil) else { throw EditorError.invalid("Cannot create staging file.") }
        do {
            let out = try FileHandle(forWritingTo: staging); defer { try? out.close() }
            try out.write(contentsOf: toc); try out.write(contentsOf: Data(repeating: 0, count: Int(dataBegin) - toc.count))
            let files = order.filter { $0.kind != .directory }
            for (i, n) in files.enumerated() {
                guard out.offsetInFile == n.plannedOffset, let source = n.source else { throw EditorError.invalid("Internal layout error at \(n.path).") }
                var written: UInt64 = 0, first = true
                try stream(source) { d in
                    var chunk = d
                    if first, let o = n.headerOverride { chunk = o + d.dropFirst(16) }
                    first = false; written += UInt64(chunk.count); try out.write(contentsOf: chunk)
                }
                guard written == n.storedLength else { throw EditorError.invalid("Source size changed while rebuilding \(n.path).") }
                let pad = Int((512 - out.offsetInFile % 512) % 512)
                if pad > 0 { try out.write(contentsOf: Data(repeating: 0, count: pad)) }
                if let progress, !progress(Double(i + 1) / Double(max(1, files.count))) { throw EditorError.cancelled }
            }
            try out.synchronize(); try out.close()
            try fm.moveItem(at: staging, to: output)
        } catch { try? fm.removeItem(at: staging); throw error }
    }
}

private extension Data {
    func le16(_ o: Int) -> UInt16 { UInt16(self[startIndex + o]) | UInt16(self[startIndex + o + 1]) << 8 }
    func le24(_ o: Int) -> UInt32 { UInt32(self[startIndex + o]) | UInt32(self[startIndex + o + 1]) << 8 | UInt32(self[startIndex + o + 2]) << 16 }
    func le32(_ o: Int) -> UInt32 { le24(o) | UInt32(self[startIndex + o + 3]) << 24 }
    mutating func putU16(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func putU24(_ v: UInt32) { append(UInt8(v & 0xFF)); append(UInt8((v >> 8) & 0xFF)); append(UInt8((v >> 16) & 0xFF)) }
    mutating func putU32(_ v: UInt32) { putU24(v); append(UInt8((v >> 24) & 0xFF)) }
}
