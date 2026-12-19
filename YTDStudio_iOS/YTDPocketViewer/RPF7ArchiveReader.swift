import Foundation

/// Read-only RPF7 directory and entry reader for unencrypted TOCs (NONE / OPEN).
/// Encrypted AES/NG TOCs and encrypted member payloads are deliberately refused unless
/// a future implementation receives legitimate user-provided keys.
struct RPF7ArchiveReader {
    struct Entry: Identifiable {
        enum Kind { case directory, binary, resource }
        let index: Int
        let name: String
        let path: String
        let kind: Kind
        let storedSize: UInt64?
        let uncompressedSize: UInt64?
        let dataOffset: UInt64?
        let encrypted: Bool
        let compressed: Bool
        let systemFlags: UInt32?
        let graphicsFlags: UInt32?
        var id: Int { index }
    }

    enum ReaderError: LocalizedError {
        case invalidHeader(String), encryptedTOC(String), malformed(String), unsupported(String), tooLarge(String), encryptedEntry(String)
        var errorDescription: String? {
            switch self {
            case .invalidHeader(let s), .malformed(let s), .unsupported(let s), .tooLarge(let s), .encryptedEntry(let s): return s
            case .encryptedTOC(let s): return s
            }
        }
    }

    private struct RawEntry {
        let index: Int
        let name: String
        let kind: Entry.Kind
        let storedSize: UInt64?
        let uncompressedSize: UInt64?
        let dataOffset: UInt64?
        let encrypted: Bool
        let compressed: Bool
        let systemFlags: UInt32?
        let graphicsFlags: UInt32?
        let childrenIndex: Int
        let childrenCount: Int
    }

    private let data: Data
    private let dataRegionStart: UInt64
    private let entriesByIndex: [Int: Entry]
    let entries: [Entry]
    let encryptionLabel: String
    let entryCount: Int
    let namesLength: Int
    let nameOffsetShift: Int

    init(url: URL) throws {
        #if os(iOS) || os(macOS)
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #endif
        data = try Data(contentsOf: url, options: [.mappedIfSafe])
        // "RPF7" bytes (0x37465052) or "7FPR" bytes (0x52504637, GTA V's own byte order: CodeWalker, the iOS port).
        guard data.count >= 16, [0x37465052, 0x52504637].contains(try data.readU32LE(at: 0)) else {
            throw ReaderError.invalidHeader("The file does not contain a valid RPF7 header.")
        }
        let count32 = try data.readU32LE(at: 4)
        let namesInfo = try data.readU32LE(at: 8)
        let encryption = try data.readU32LE(at: 12)
        guard count32 > 0, count32 <= 2_000_000 else { throw ReaderError.malformed("RPF7 entry count is invalid or exceeds the safe parser limit.") }
        entryCount = Int(count32)
        namesLength = Int(namesInfo & 0x0FFF_FFFF)
        nameOffsetShift = Int((namesInfo >> 28) & 0x7)
        switch encryption {
        case 0: encryptionLabel = "NONE (unencrypted)"
        case 0x4E45_504F: encryptionLabel = "OPEN (unencrypted TOC)"
        case 0x0FFF_FFF9: throw ReaderError.encryptedTOC("This RPF7 uses AES-encrypted TOC data. The reader does not bypass encryption; supply a legitimate supported key in a future key-enabled build.")
        case 0x0FEF_FFFF: throw ReaderError.encryptedTOC("This RPF7 uses NG-encrypted TOC data. The reader does not bypass encryption; supply a legitimate supported key in a future key-enabled build.")
        default: throw ReaderError.unsupported(String(format: "Unknown RPF7 TOC encryption marker: 0x%08X", encryption))
        }
        let tableStart = 16
        let (tableBytes, overflow) = Int(count32).multipliedReportingOverflow(by: 16)
        guard !overflow else { throw ReaderError.malformed("RPF7 table size overflow.") }
        let namesStart = tableStart + tableBytes
        let namesEnd = namesStart.addingReportingOverflow(namesLength)
        guard !namesEnd.overflow, namesEnd.partialValue <= data.count else { throw ReaderError.malformed("RPF7 TOC or name table extends beyond the archive.") }
        let names = data.subdata(in: namesStart..<namesEnd.partialValue)
        let dataStart = (namesEnd.partialValue + 511) & ~511
        guard dataStart <= data.count else { throw ReaderError.malformed("RPF7 aligned data region is outside the archive.") }
        dataRegionStart = UInt64(dataStart)

        func nameAt(_ offset: Int) throws -> String {
            guard offset >= 0, offset < names.count else { throw ReaderError.malformed("RPF7 name offset is outside the name table.") }
            let tail = names[offset...]
            guard let end = tail.firstIndex(of: 0) else { throw ReaderError.malformed("RPF7 name is not NUL terminated.") }
            let raw = names[offset..<end]
            guard let value = String(data: raw, encoding: .utf8) else { throw ReaderError.malformed("RPF7 name is not valid UTF-8.") }
            return value
        }

        var rawEntries = [RawEntry](); rawEntries.reserveCapacity(entryCount)
        for index in 0..<entryCount {
            let p = tableStart + index * 16
            let first = try data.readU32LE(at: p)
            let second = try data.readU32LE(at: p + 4)
            if second == 0x7FFF_FF00 {
                let nameOffset = Int(first)
                let name = try nameAt(nameOffset)
                let childIndex = Int(try data.readU32LE(at: p + 8))
                let childCount = Int(try data.readU32LE(at: p + 12))
                guard childIndex >= 0, childCount >= 0, childIndex <= entryCount, childCount <= entryCount - childIndex else {
                    throw ReaderError.malformed("RPF7 directory entry has an invalid child range.")
                }
                rawEntries.append(RawEntry(index: index, name: name, kind: .directory, storedSize: nil, uncompressedSize: nil, dataOffset: nil, encrypted: false, compressed: false, systemFlags: nil, graphicsFlags: nil, childrenIndex: childIndex, childrenCount: childCount))
            } else {
                let nameOffsetRaw = Int(try data.readU16LE(at: p))
                let name = try nameAt(nameOffsetRaw << nameOffsetShift)
                let size = UInt64(try data.readU24LE(at: p + 2))
                let offsetBlocksRaw = try data.readU24LE(at: p + 5)
                let offsetBlocks = UInt64(offsetBlocksRaw & 0x7F_FFFF)
                let byteOffset = offsetBlocks * 512
                let isResource = (second & 0x8000_0000) != 0
                if isResource {
                    let system = try data.readU32LE(at: p + 8)
                    let graphics = try data.readU32LE(at: p + 12)
                    let actualSize: UInt64?
                    if size == 0xFF_FFFF {
                        guard byteOffset <= UInt64(data.count), UInt64(data.count) - byteOffset >= 16 else { throw ReaderError.malformed("RPF7 large resource size sentinel points outside the archive.") }
                        let b = Int(byteOffset)
                        actualSize = UInt64(data[b + 7]) | (UInt64(data[b + 14]) << 8) | (UInt64(data[b + 5]) << 16) | (UInt64(data[b + 2]) << 24)
                    } else { actualSize = size }
                    rawEntries.append(RawEntry(index: index, name: name, kind: .resource, storedSize: actualSize, uncompressedSize: nil, dataOffset: byteOffset, encrypted: false, compressed: false, systemFlags: system, graphicsFlags: graphics, childrenIndex: 0, childrenCount: 0))
                } else {
                    let unpacked = UInt64(try data.readU32LE(at: p + 8))
                    let encryptionType = try data.readU32LE(at: p + 12)
                    guard encryptionType <= 1 else { throw ReaderError.malformed("RPF7 binary entry has an unknown per-file encryption value.") }
                    rawEntries.append(RawEntry(index: index, name: name, kind: .binary, storedSize: size == 0 ? unpacked : size, uncompressedSize: unpacked, dataOffset: byteOffset, encrypted: encryptionType == 1, compressed: size != 0, systemFlags: nil, graphicsFlags: nil, childrenIndex: 0, childrenCount: 0))
                }
            }
        }

        guard let root = rawEntries.first, case .directory = root.kind else { throw ReaderError.malformed("RPF7 root entry is not a directory.") }
        var resolved = [Int: Entry](); var order = [Entry](); var visited = Set<Int>()
        func visit(_ index: Int, _ prefix: String, _ depth: Int) throws {
            guard depth <= 128, index >= 0, index < rawEntries.count, !visited.contains(index) else {
                throw ReaderError.malformed("RPF7 directory tree contains a cycle, duplicate reference, or excessive depth.")
            }
            visited.insert(index)
            let raw = rawEntries[index]
            let path = prefix.isEmpty ? raw.name : (raw.name.isEmpty ? prefix : prefix + "/" + raw.name)
            let entry = Entry(index: raw.index, name: raw.name, path: path, kind: raw.kind, storedSize: raw.storedSize, uncompressedSize: raw.uncompressedSize, dataOffset: raw.dataOffset, encrypted: raw.encrypted, compressed: raw.compressed, systemFlags: raw.systemFlags, graphicsFlags: raw.graphicsFlags)
            resolved[index] = entry
            if index != 0 { order.append(entry) }
            if case .directory = raw.kind {
                for child in raw.childrenIndex..<(raw.childrenIndex + raw.childrenCount) {
                    try visit(child, path, depth + 1)
                }
            }
        }
        try visit(0, "", 0)
        entriesByIndex = resolved
        entries = order
        _ = dataStart // Header/data boundary is validated; entry offsets are absolute 512-byte units.
    }

    func extract(entryIndex: Int, maximumBytes: Int = 128 * 1024 * 1024) throws -> Data {
        guard let entry = entriesByIndex[entryIndex] else { throw ReaderError.malformed("The selected RPF7 entry does not exist in the directory tree.") }
        guard entry.kind != .directory, let offset = entry.dataOffset, let size = entry.storedSize else {
            throw ReaderError.unsupported("Directories do not contain extractable file data.")
        }
        guard !entry.encrypted else { throw ReaderError.encryptedEntry("This binary RPF7 member is encrypted and cannot be extracted without a legitimate key.") }
        guard size > 0, size <= UInt64(maximumBytes), offset >= dataRegionStart, offset <= UInt64(data.count), size <= UInt64(data.count) - offset else {
            throw ReaderError.tooLarge("Selected RPF7 member is empty, truncated, or exceeds the current in-app open limit.")
        }
        let start = Int(offset), end = start + Int(size)
        let stored = data.subdata(in: start..<end)
        if entry.kind == .resource {
            // Game archives often lack an RSC7 header here; rebuild it from the entry's page flags.
            guard stored.count > 16, let sys = entry.systemFlags, let gfx = entry.graphicsFlags else {
                throw ReaderError.malformed("Resource entry is truncated.")
            }
            var header = Data("RSC7".utf8)
            for value in [((sys >> 28) << 4) | (gfx >> 28), sys, gfx] {
                withUnsafeBytes(of: value.littleEndian) { header.append(contentsOf: $0) }
            }
            return header + stored.dropFirst(16)
        }
        guard let unpacked = entry.uncompressedSize else { throw ReaderError.malformed("Binary entry is missing its uncompressed size.") }
        guard unpacked > 0, unpacked <= UInt64(maximumBytes) else { throw ReaderError.tooLarge("Declared uncompressed member size exceeds the in-app open limit.") }
        if !entry.compressed { return stored }
        var outputLength = 0
        let output = stored.withUnsafeBytes { raw -> UnsafeMutablePointer<UInt8>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return ytd_inflate_raw(base, stored.count, &outputLength)
        }
        guard let output else { throw ReaderError.malformed("Raw DEFLATE decompression failed for this RPF7 member.") }
        defer { ytd_free(output) }
        guard UInt64(outputLength) == unpacked else { throw ReaderError.malformed("RPF7 member decompressed to a size different from its declared uncompressed size.") }
        return Data(bytes: output, count: outputLength)
    }
}

private extension Data {
    func readU16LE(at offset: Int) throws -> UInt16 {
        guard offset >= 0, offset <= count - 2 else { throw RPF7ArchiveReader.ReaderError.malformed("Unexpected end of RPF7 data.") }
        return UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }
    func readU24LE(at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= count - 3 else { throw RPF7ArchiveReader.ReaderError.malformed("Unexpected end of RPF7 data.") }
        return UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 | UInt32(self[offset + 2]) << 16
    }
    func readU32LE(at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset <= count - 4 else { throw RPF7ArchiveReader.ReaderError.malformed("Unexpected end of RPF7 data.") }
        return UInt32(self[offset]) | UInt32(self[offset + 1]) << 8 | UInt32(self[offset + 2]) << 16 | UInt32(self[offset + 3]) << 24
    }
}
