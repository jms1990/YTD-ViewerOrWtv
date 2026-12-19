import Foundation

// Foundation-only ZIP reader/writer (PKWARE APPNOTE 6.3.x): stored and DEFLATE members, ZIP64 sizes
// and offsets, CRC-32 verification on every extraction. Streams through 1 MiB buffers, so memory use
// does not depend on member size. Used for .zip and .oiv packages by the universal importer; the
// existing libarchive path is still used for 7z/RAR/TAR.

enum ZipError: LocalizedError {
    case invalid(String), unsupported(String), unsafePath(String), crcMismatch(String), cancelled
    var errorDescription: String? {
        switch self {
        case .invalid(let m): return "Invalid ZIP: \(m)"
        case .unsupported(let m): return "Unsupported ZIP feature: \(m)"
        case .unsafePath(let p): return "Unsafe path in archive refused: \(p)"
        case .crcMismatch(let p): return "CRC-32 mismatch (damaged data) in \(p)"
        case .cancelled: return "Cancelled."
        }
    }
}

/// Streaming raw-DEFLATE (de)compressor over zlib, via YTDInflater.c.
final class RawDeflateStream {
    private let handle: UnsafeMutableRawPointer
    private let deflating: Bool
    private var finished = false
    init(deflating: Bool, level: Int32 = 6) throws {
        guard let h = ytd_stream_new(deflating ? 1 : 0, level) else { throw ZipError.invalid("zlib initialisation failed") }
        handle = h; self.deflating = deflating
    }
    deinit { ytd_stream_free(handle) }
    var isFinished: Bool { finished }

    /// Feeds `input` (may be empty with finish=true to flush) and passes every produced chunk to `sink`.
    func process(_ input: Data, finish: Bool = false, sink: (Data) throws -> Void) throws {
        guard !finished else { return }
        var out = [UInt8](repeating: 0, count: 1 << 18)
        let bytes = [UInt8](input)
        var offset = 0
        while true {
            var consumed = 0, produced = 0
            let rc: Int32 = bytes.withUnsafeBufferPointer { inBuf in
                out.withUnsafeMutableBufferPointer { outBuf in
                    ytd_stream_step(handle, inBuf.baseAddress.map { $0 + offset }, bytes.count - offset,
                                    outBuf.baseAddress, outBuf.count, finish ? 1 : 0, &consumed, &produced)
                }
            }
            guard rc >= 0 else { throw ZipError.invalid("DEFLATE stream error \(rc)") }
            offset += consumed
            if produced > 0 { try sink(Data(out[0..<produced])) }
            if rc == 1 { finished = true; return }
            if consumed == 0 && produced == 0 { return }
            let drained = offset >= bytes.count && produced < out.count
            if drained && !(finish && deflating) { return }
        }
    }
}

enum ZipCRC {
    static func update(_ crc: UInt32, _ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let b = raw.bindMemory(to: UInt8.self).baseAddress else { return crc }
            return ytd_crc32(crc, b, raw.count)
        }
    }
}

final class ZipArchiveReader {
    struct Entry: Identifiable {
        var id: String { path }
        let path: String
        let method: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let flags: UInt16
        var isDirectory: Bool { path.hasSuffix("/") }
        var isEncrypted: Bool { flags & 1 != 0 }
    }

    let url: URL
    private(set) var entries: [Entry] = []
    private let handle: FileHandle
    private let fileSize: UInt64

    /// Hostile-archive limits: total declared size and member count.
    static let maxEntries = 200_000

    init(url: URL) throws {
        self.url = url
        handle = try FileHandle(forReadingFrom: url)
        fileSize = UInt64(StudioFiles.size(url))
        try parse()
    }
    deinit { try? handle.close() }

    private func read(at offset: UInt64, _ count: Int) throws -> Data {
        try handle.seek(toOffset: offset)
        let d = try handle.read(upToCount: count) ?? Data()
        guard d.count == count else { throw ZipError.invalid("unexpected end of file") }
        return d
    }

    private func parse() throws {
        guard fileSize >= 22 else { throw ZipError.invalid("file too small") }
        let tailLen = Int(min(fileSize, 65_557))
        let tail = try read(at: fileSize - UInt64(tailLen), tailLen)
        var eocd = -1
        var i = tail.count - 22
        while i >= 0 { if tail[i] == 0x50, tail[i + 1] == 0x4B, tail[i + 2] == 0x05, tail[i + 3] == 0x06 { eocd = i; break }; i -= 1 }
        guard eocd >= 0 else { throw ZipError.invalid("end of central directory not found") }
        var count = UInt64(try tail.u16(eocd + 10))
        var cdSize = UInt64(try tail.u32(eocd + 12))
        var cdOffset = UInt64(try tail.u32(eocd + 16))
        if count == 0xFFFF || cdSize == 0xFFFF_FFFF || cdOffset == 0xFFFF_FFFF {
            // ZIP64 end of central directory locator sits 20 bytes before the EOCD.
            guard eocd >= 20, try tail.u32(eocd - 20) == 0x0706_4B50 else { throw ZipError.invalid("ZIP64 locator missing") }
            let z64 = try tail.u64(eocd - 20 + 8)
            let rec = try read(at: z64, 56)
            guard try rec.u32(0) == 0x0606_4B50 else { throw ZipError.invalid("ZIP64 end record missing") }
            count = try rec.u64(32); cdSize = try rec.u64(40); cdOffset = try rec.u64(48)
        }
        guard count <= UInt64(Self.maxEntries), cdOffset + cdSize <= fileSize, cdSize < 512 << 20 else { throw ZipError.invalid("central directory out of range") }
        let cd = try read(at: cdOffset, Int(cdSize))
        var o = 0
        var result: [Entry] = []
        for _ in 0..<count {
            guard o + 46 <= cd.count, try cd.u32(o) == 0x0201_4B50 else { throw ZipError.invalid("damaged central directory") }
            let flags = try cd.u16(o + 8), method = try cd.u16(o + 10), crc = try cd.u32(o + 16)
            var csize = UInt64(try cd.u32(o + 20)), usize = UInt64(try cd.u32(o + 24))
            let nlen = Int(try cd.u16(o + 28)), xlen = Int(try cd.u16(o + 30)), clen = Int(try cd.u16(o + 32))
            var local = UInt64(try cd.u32(o + 42))
            guard o + 46 + nlen + xlen + clen <= cd.count else { throw ZipError.invalid("damaged central directory entry") }
            let nameData = cd.subdata(in: (o + 46)..<(o + 46 + nlen))
            let name = (flags & 0x800 != 0 ? String(data: nameData, encoding: .utf8) : String(data: nameData, encoding: .utf8) ?? String(data: nameData, encoding: .isoLatin1)) ?? ""
            var x = o + 46 + nlen
            let xend = x + xlen
            while x + 4 <= xend {
                let id = try cd.u16(x), sz = Int(try cd.u16(x + 2))
                if id == 0x0001 {
                    var p = x + 4
                    if usize == 0xFFFF_FFFF, p + 8 <= x + 4 + sz { usize = try cd.u64(p); p += 8 }
                    if csize == 0xFFFF_FFFF, p + 8 <= x + 4 + sz { csize = try cd.u64(p); p += 8 }
                    if local == 0xFFFF_FFFF, p + 8 <= x + 4 + sz { local = try cd.u64(p); p += 8 }
                }
                x += 4 + sz
            }
            let path = name.replacingOccurrences(of: "\\", with: "/")
            result.append(Entry(path: path, method: method, crc32: crc, compressedSize: csize, uncompressedSize: usize, localHeaderOffset: local, flags: flags))
            o += 46 + nlen + xlen + clen
        }
        entries = result
    }

    func entry(_ path: String) -> Entry? {
        let p = path.replacingOccurrences(of: "\\", with: "/").lowercased()
        return entries.first { $0.path.lowercased() == p }
    }

    private func dataStart(_ e: Entry) throws -> UInt64 {
        let h = try read(at: e.localHeaderOffset, 30)
        guard try h.u32(0) == 0x0403_4B50 else { throw ZipError.invalid("local header missing for \(e.path)") }
        let start = e.localHeaderOffset + 30 + UInt64(try h.u16(26)) + UInt64(try h.u16(28))
        guard start + e.compressedSize <= fileSize else { throw ZipError.invalid("\(e.path) extends beyond the file") }
        return start
    }

    /// Streams the member's uncompressed bytes to `sink`, verifying size and CRC-32.
    func stream(_ e: Entry, cancel: CancelFlag? = nil, sink: (Data) throws -> Void) throws {
        guard !e.isEncrypted else { throw ZipError.unsupported("encrypted member \(e.path)") }
        guard e.method == 0 || e.method == 8 else { throw ZipError.unsupported("compression method \(e.method) in \(e.path)") }
        var remaining = e.compressedSize
        try handle.seek(toOffset: try dataStart(e))
        var crc: UInt32 = 0, total: UInt64 = 0
        let inflater = e.method == 8 ? try RawDeflateStream(deflating: false) : nil
        func emit(_ d: Data) throws {
            total += UInt64(d.count)
            guard total <= e.uncompressedSize else { throw ZipError.invalid("\(e.path) inflates beyond its declared size") }
            crc = ZipCRC.update(crc, d); try sink(d)
        }
        while remaining > 0 {
            if cancel?.isSet == true { throw ZipError.cancelled }
            let chunk = try studioAutoreleasepool { try handle.read(upToCount: Int(min(remaining, 1 << 20))) ?? Data() }
            guard !chunk.isEmpty else { throw ZipError.invalid("unexpected end of \(e.path)") }
            remaining -= UInt64(chunk.count)
            if let inflater { try inflater.process(chunk, sink: emit) } else { try emit(chunk) }
        }
        if let inflater, !inflater.isFinished { try inflater.process(Data(), sink: emit) }
        guard total == e.uncompressedSize else { throw ZipError.invalid("\(e.path) has \(total) bytes, header says \(e.uncompressedSize)") }
        guard crc == e.crc32 else { throw ZipError.crcMismatch(e.path) }
    }

    func data(_ e: Entry, maximumBytes: UInt64 = 256 << 20) throws -> Data {
        guard e.uncompressedSize <= maximumBytes else { throw ZipError.unsupported("\(e.path) is too large to load in memory") }
        var out = Data(); out.reserveCapacity(Int(e.uncompressedSize))
        try stream(e) { out.append($0) }
        return out
    }

    func extract(_ e: Entry, to destination: URL, cancel: CancelFlag? = nil) throws {
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let tmp = destination.deletingLastPathComponent().appendingPathComponent(".partial-\(UUID().uuidString)")
        _ = FileManager.default.createFile(atPath: tmp.path, contents: nil)
        do {
            let out = try FileHandle(forWritingTo: tmp)
            defer { try? out.close() }
            try stream(e, cancel: cancel) { try out.write(contentsOf: $0) }
        } catch { try? FileManager.default.removeItem(at: tmp); throw error }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tmp, to: destination)
    }

    /// Extracts every member below `folder` with traversal protection. Returns extracted file count.
    @discardableResult
    func extractAll(to folder: URL, cancel: CancelFlag? = nil, progress: ((Int, Int) -> Void)? = nil) throws -> Int {
        var n = 0
        for (i, e) in entries.enumerated() {
            if cancel?.isSet == true { throw ZipError.cancelled }
            guard StudioFiles.isSafeRelativePath(e.path) else { throw ZipError.unsafePath(e.path) }
            let dest = folder.appendingPathComponent(e.path)
            if e.isDirectory { try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true); continue }
            try extract(e, to: dest, cancel: cancel); n += 1
            progress?(i + 1, entries.count)
        }
        return n
    }
}

/// Writes a new ZIP (never appends to or overwrites an existing file). DEFLATE output is used only
/// when it is smaller than the input; otherwise the member is stored.
final class ZipArchiveWriter {
    private struct Record { let path: Data, method: UInt16, crc: UInt32, csize: UInt64, usize: UInt64, offset: UInt64 }
    private let out: FileHandle
    private let staging: URL
    private let destination: URL
    private var records: [Record] = []
    private var position: UInt64 = 0
    private var closed = false

    init(creating url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { throw ZipError.invalid("refusing to overwrite \(url.lastPathComponent)") }
        destination = url
        staging = url.deletingLastPathComponent().appendingPathComponent(".zip-staging-\(UUID().uuidString)")
        _ = FileManager.default.createFile(atPath: staging.path, contents: nil)
        out = try FileHandle(forWritingTo: staging)
    }
    deinit { if !closed { try? out.close(); try? FileManager.default.removeItem(at: staging) } }

    private func put(_ d: Data) throws { try out.write(contentsOf: d); position += UInt64(d.count) }
    private func le16(_ v: UInt16) -> Data { Data([UInt8(v & 0xFF), UInt8(v >> 8)]) }
    private func le32(_ v: UInt32) -> Data { Data((0..<4).map { UInt8((v >> UInt32(8 * $0)) & 0xFF) }) }
    private func le64(_ v: UInt64) -> Data { Data((0..<8).map { UInt8((v >> UInt64(8 * $0)) & 0xFF) }) }

    func addDirectory(_ path: String) throws {
        let p = path.hasSuffix("/") ? path : path + "/"
        try writeMember(path: p, method: 0, crc: 0, payload: nil, usize: 0)
    }

    func add(path: String, data: Data, compress: Bool = true) throws {
        guard StudioFiles.isSafeRelativePath(path) else { throw ZipError.unsafePath(path) }
        let crc = ZipCRC.update(0, data)
        if compress, data.count > 64 {
            var packed = Data()
            let s = try RawDeflateStream(deflating: true, level: 6)
            try s.process(data, finish: true) { packed.append($0) }
            if packed.count < data.count { return try writeMember(path: path, method: 8, crc: crc, payload: packed, usize: UInt64(data.count)) }
        }
        try writeMember(path: path, method: 0, crc: crc, payload: data, usize: UInt64(data.count))
    }

    /// Adds files using a small, pressure-aware in-memory threshold. Larger files are DEFLATE-compressed in
    /// bounded chunks into a temporary file next to the ZIP (CRC computed on the way), then copied in chunks;
    /// if compression doesn't make the member smaller it is stored. Memory stays at a few chunks per member.
    func add(path: String, file: URL, compress: Bool = true) throws {
        let size = StudioFiles.size(file)
        guard size >= 0 else { throw ZipError.invalid("cannot read \(file.lastPathComponent)") }
        guard StudioFiles.isSafeRelativePath(path) else { throw ZipError.unsafePath(path) }
        let inMemoryLimit = min(4 << 20, max(64 << 10, StudioMemory.maxInMemoryResourceBytes))
        if size <= inMemoryLimit {
            return try add(path: path, data: try Data(contentsOf: file), compress: compress)
        }
        let h = try FileHandle(forReadingFrom: file); defer { try? h.close() }
        let chunkSize = max(64 << 10, StudioMemory.ioChunkBytes)
        var crc: UInt32 = 0
        if compress {
            let tmp = destination.deletingLastPathComponent().appendingPathComponent(".deflate-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: tmp.path, contents: nil)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let t = try FileHandle(forWritingTo: tmp)
            var packedBytes: UInt64 = 0
            do {
                let s = try RawDeflateStream(deflating: true, level: 6)
                // Each read is drained inside its own pool: on Darwin, FileHandle reads are autoreleased and would
                // otherwise stay resident until the whole member is done (a 96 MB member grew the footprint by ~190 MB).
                while try studioAutoreleasepool({ () throws -> Bool in
                    guard let c = try h.read(upToCount: chunkSize), !c.isEmpty else { return false }
                    crc = ZipCRC.update(crc, c)
                    try s.process(c, finish: false) { try t.write(contentsOf: $0); packedBytes += UInt64($0.count) }
                    return true
                }) {}
                try s.process(Data(), finish: true) { try t.write(contentsOf: $0); packedBytes += UInt64($0.count) }
                try t.close()
            } catch { try? t.close(); throw error }
            if packedBytes < UInt64(size) {
                let r = try FileHandle(forReadingFrom: tmp); defer { try? r.close() }
                return try writeMember(path: path, method: 8, crc: crc, payload: nil, usize: UInt64(size), streamFrom: r, csize: packedBytes)
            }
            try h.seek(toOffset: 0)
        } else {
            while try studioAutoreleasepool({ () throws -> Bool in
                guard let c = try h.read(upToCount: chunkSize), !c.isEmpty else { return false }
                crc = ZipCRC.update(crc, c); return true
            }) {}
            try h.seek(toOffset: 0)
        }
        try writeMember(path: path, method: 0, crc: crc, payload: nil, usize: UInt64(size), streamFrom: h)
    }

    private func writeMember(path: String, method: UInt16, crc: UInt32, payload: Data?, usize: UInt64, streamFrom: FileHandle? = nil, csize streamedSize: UInt64? = nil) throws {
        let name = Data(path.utf8)
        let csize = payload.map { UInt64($0.count) } ?? streamedSize ?? usize
        let offset = position
        let zip64 = csize >= 0xFFFF_FFFF || usize >= 0xFFFF_FFFF || offset >= 0xFFFF_FFFF
        var h = le32(0x0403_4B50) + le16(zip64 ? 45 : 20) + le16(0x800) + le16(method) + le16(0) + le16(0x21)
        h += le32(crc) + le32(zip64 ? 0xFFFF_FFFF : UInt32(csize)) + le32(zip64 ? 0xFFFF_FFFF : UInt32(usize))
        h += le16(UInt16(name.count)) + le16(zip64 ? 20 : 0) + name
        if zip64 { h += le16(1) + le16(16) + le64(usize) + le64(csize) }
        try put(h)
        if let payload { try put(payload) }
        else if let src = streamFrom {
            while try studioAutoreleasepool({ () throws -> Bool in
                guard let c = try src.read(upToCount: 1 << 20), !c.isEmpty else { return false }
                try put(c); return true
            }) {}
        }
        records.append(Record(path: name, method: method, crc: crc, csize: csize, usize: usize, offset: offset))
    }

    func finish() throws -> URL {
        let cdStart = position
        for r in records {
            let z = r.csize >= 0xFFFF_FFFF || r.usize >= 0xFFFF_FFFF || r.offset >= 0xFFFF_FFFF
            var c = le32(0x0201_4B50) + le16(z ? 45 : 20) + le16(z ? 45 : 20) + le16(0x800) + le16(r.method) + le16(0) + le16(0x21)
            c += le32(r.crc) + le32(z ? 0xFFFF_FFFF : UInt32(r.csize)) + le32(z ? 0xFFFF_FFFF : UInt32(r.usize))
            c += le16(UInt16(r.path.count)) + le16(z ? 28 : 0) + le16(0) + le16(0) + le16(0) + le32(0)
            c += le32(z ? 0xFFFF_FFFF : UInt32(r.offset)) + r.path
            if z { c += le16(1) + le16(24) + le64(r.usize) + le64(r.csize) + le64(r.offset) }
            try put(c)
        }
        let cdSize = position - cdStart
        let needs64 = records.count >= 0xFFFF || cdStart >= 0xFFFF_FFFF || cdSize >= 0xFFFF_FFFF
        if needs64 {
            let recStart = position
            var z = le32(0x0606_4B50) + le64(44) + le16(45) + le16(45) + le32(0) + le32(0)
            z += le64(UInt64(records.count)) + le64(UInt64(records.count)) + le64(cdSize) + le64(cdStart)
            try put(z)
            try put(le32(0x0706_4B50) + le32(0) + le64(recStart) + le32(1))
        }
        let n = UInt16(min(records.count, 0xFFFF))
        try put(le32(0x0605_4B50) + le16(0) + le16(0) + le16(n) + le16(n)
                + le32(needs64 ? 0xFFFF_FFFF : UInt32(cdSize)) + le32(needs64 ? 0xFFFF_FFFF : UInt32(cdStart)) + le16(0))
        try out.synchronize(); try out.close(); closed = true
        // Validate by re-reading every member before the file becomes visible.
        let check = try ZipArchiveReader(url: staging)
        guard check.entries.count == records.count else { try? FileManager.default.removeItem(at: staging); throw ZipError.invalid("written archive failed validation") }
        do { for e in check.entries where !e.isDirectory { try check.stream(e) { _ in } } }
        catch { try? FileManager.default.removeItem(at: staging); throw error }
        try FileManager.default.moveItem(at: staging, to: destination)
        return destination
    }
}
