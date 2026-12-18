import Foundation

struct RPF7WriteFile: Sendable {
    let path: String
    let sourceURL: URL
}

/// Creates unencrypted OPEN-style RPF7 archives from existing files.
/// Binary members are stored uncompressed; RSC7 members retain their resource page flags.
/// AES/NG encryption, compressed binary members, and oversized resource sentinels are not written.
enum RPF7ArchiveWriter {
    enum WriterError: LocalizedError {
        case invalidPath(String), duplicatePath(String), invalidFile(String), unsupportedFile(String), limit(String)
        var errorDescription: String? {
            switch self {
            case .invalidPath(let s), .duplicatePath(let s), .invalidFile(let s), .unsupportedFile(let s), .limit(let s): return s
            }
        }
    }

    private final class DirectoryNode {
        let name: String
        var directories: [String: DirectoryNode] = [:]
        var files: [String: FileRecord] = [:]
        init(_ name: String) { self.name = name }
    }
    private struct FileRecord {
        let input: RPF7WriteFile
        let size: UInt64
        let isResource: Bool
        let systemFlags: UInt32
        let graphicsFlags: UInt32
    }
    private enum EntryKind { case directory, binary, resource }
    private struct PlannedEntry {
        var name: String
        var kind: EntryKind
        var nameOffsetBytes: UInt32 = 0
        var nameOffsetUnits: UInt16 = 0
        var childrenIndex: UInt32 = 0
        var childrenCount: UInt32 = 0
        var file: FileRecord?
        var dataOffsetBlocks: UInt32 = 0
    }

    static func write(files: [RPF7WriteFile], to outputURL: URL) throws {
        guard !files.isEmpty else { throw WriterError.limit("Add at least one asset before building an RPF7 archive.") }
        let root = DirectoryNode("")
        var allNames = Set<String>([""])
        for input in files {
            let path = input.path
            guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0"),
                  !path.split(separator: "/", omittingEmptySubsequences: false).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
                throw WriterError.invalidPath("Unsafe RPF path: \(path)")
            }
            let parts = path.split(separator: "/").map(String.init)
            guard !parts.isEmpty else { throw WriterError.invalidPath("RPF path is empty.") }
            var directory = root
            for part in parts.dropLast() {
                allNames.insert(part)
                if directory.files[part] != nil { throw WriterError.duplicatePath("A file and directory share the name \(part).") }
                if directory.directories[part] == nil { directory.directories[part] = DirectoryNode(part) }
                directory = directory.directories[part]!
            }
            let filename = parts.last!
            allNames.insert(filename)
            guard directory.files[filename] == nil, directory.directories[filename] == nil else {
                throw WriterError.duplicatePath("Duplicate RPF path: \(path)")
            }
            #if os(iOS) || os(macOS)
            let scoped = input.sourceURL.startAccessingSecurityScopedResource()
            defer { if scoped { input.sourceURL.stopAccessingSecurityScopedResource() } }
            #endif
            let values = try input.sourceURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let sizeInt = values.fileSize, sizeInt > 0 else {
                throw WriterError.invalidFile("\(input.sourceURL.lastPathComponent) is not a nonempty regular file.")
            }
            let size = UInt64(sizeInt)
            let handle = try FileHandle(forReadingFrom: input.sourceURL)
            let header = try handle.read(upToCount: 16) ?? Data()
            try? handle.close()
            let resource = header.starts(with: Data("RSC7".utf8))
            let system = resource && header.count >= 16 ? header.readU32LE(8) : 0
            let graphics = resource && header.count >= 16 ? header.readU32LE(12) : 0
            if resource {
                guard size >= 16, size <= UInt64(UInt32.max) else {
                    throw WriterError.limit("RSC7 member \(path) exceeds the writer's 24-bit resource-size field. Large-resource sentinel writing is not implemented.")
                }
            } else if size > UInt64(UInt32.max) {
                throw WriterError.limit("Binary member \(path) exceeds the RPF7 32-bit uncompressed-size field.")
            }
            directory.files[filename] = FileRecord(input: input, size: size, isResource: resource, systemFlags: system, graphicsFlags: graphics)
        }

        guard allNames.count <= 2_000_000 else { throw WriterError.limit("Too many unique names for an RPF7 archive.") }
        var planned = [PlannedEntry(name: "", kind: .directory)]
        var queue: [(DirectoryNode, Int)] = [(root, 0)]
        var cursor = 0
        while cursor < queue.count {
            let (directory, parentIndex) = queue[cursor]
            cursor += 1
            let childNames = Set(directory.directories.keys).union(directory.files.keys).sorted()
            let childStart = planned.count
            planned[parentIndex].childrenIndex = UInt32(childStart)
            planned[parentIndex].childrenCount = UInt32(childNames.count)
            for name in childNames {
                if let childDirectory = directory.directories[name] {
                    let index = planned.count
                    planned.append(PlannedEntry(name: name, kind: .directory))
                    queue.append((childDirectory, index))
                } else if let file = directory.files[name] {
                    planned.append(PlannedEntry(name: name, kind: file.isResource ? .resource : .binary, file: file))
                }
            }
            guard planned.count <= 2_000_000 else { throw WriterError.limit("RPF7 entry count exceeds the writer's safety limit.") }
        }

        let (nameTable, shift, offsets) = try makeNameTable(names: allNames)
        for index in planned.indices {
            let offset = offsets[planned[index].name] ?? 0
            planned[index].nameOffsetBytes = UInt32(offset)
            guard offset % (1 << shift) == 0, offset >> shift <= Int(UInt16.max) else {
                throw WriterError.limit("RPF7 name table offset cannot be represented.")
            }
            planned[index].nameOffsetUnits = UInt16(offset >> shift)
        }

        let tableBytes = planned.count * 16
        let namesStart = 16 + tableBytes
        let dataStart = (namesStart + nameTable.count + 511) & ~511
        var dataCursor = UInt64(dataStart)
        for index in planned.indices where planned[index].file != nil {
            let block = dataCursor / 512
            guard block <= 0x7F_FFFF else { throw WriterError.limit("RPF7 data offset exceeds the stock 4 GiB addressing range.") }
            planned[index].dataOffsetBlocks = UInt32(block)
            let size = planned[index].file!.size
            let (end, overflow) = dataCursor.addingReportingOverflow(size)
            guard !overflow else { throw WriterError.limit("RPF7 output size overflow.") }
            dataCursor = (end + 511) & ~UInt64(511)
            guard dataCursor <= UInt64(0x7F_FFFF) * 512 else {
                throw WriterError.limit("RPF7 output exceeds the format's approximately 4 GiB addressable range.")
            }
        }

        var toc = Data()
        // GTA V's own byte order: the integer 0x52504637 little-endian = bytes "7FPR" (CodeWalker RpfFile.cs and the
        // GTA V iOS port's loader both check this value; an "RPF7"-byte header is refused by CodeWalker).
        toc.append(contentsOf: Array("7FPR".utf8))
        toc.appendU32LE(UInt32(planned.count))
        toc.appendU32LE(UInt32(nameTable.count) | (UInt32(shift) << 28))
        toc.appendU32LE(0x4E45_504F) // OPEN — unencrypted TOC
        for entry in planned {
            switch entry.kind {
            case .directory:
                toc.appendU32LE(entry.nameOffsetBytes)
                toc.appendU32LE(0x7FFF_FF00)
                toc.appendU32LE(entry.childrenIndex)
                toc.appendU32LE(entry.childrenCount)
            case .binary:
                guard let file = entry.file else { throw WriterError.invalidFile("Missing binary member data.") }
                toc.appendU16LE(entry.nameOffsetUnits)
                toc.appendU24LE(0) // zero means stored/uncompressed
                toc.appendU24LE(entry.dataOffsetBlocks)
                toc.appendU32LE(UInt32(file.size))
                toc.appendU32LE(0) // per-file encryption NONE
            case .resource:
                guard let file = entry.file else { throw WriterError.invalidFile("Missing RSC7 member data.") }
                toc.appendU16LE(entry.nameOffsetUnits)
                toc.appendU24LE(UInt32(min(file.size, 0xFF_FFFF)))
                toc.appendU24LE(entry.dataOffsetBlocks | 0x80_0000)
                toc.appendU32LE(file.systemFlags)
                toc.appendU32LE(file.graphicsFlags)
            }
        }
        toc.append(nameTable)
        guard toc.count <= dataStart else { throw WriterError.limit("RPF7 TOC overlaps the aligned data region.") }

        let manager = FileManager.default
        guard !manager.fileExists(atPath: outputURL.path) else {
            throw WriterError.invalidFile("The selected RPF7 output path already exists. Choose a new output filename so existing files are never overwritten.")
        }
        for file in files where file.sourceURL.standardizedFileURL == outputURL.standardizedFileURL {
            throw WriterError.invalidFile("The output path cannot replace one of its own source assets.")
        }
        let stagingURL = outputURL.appendingPathExtension("building-\(UUID().uuidString)")
        guard manager.createFile(atPath: stagingURL.path, contents: nil) else {
            throw WriterError.invalidFile("Could not create the temporary RPF7 output file.")
        }
        do {
            let output = try FileHandle(forWritingTo: stagingURL)
            defer { try? output.close() }
            try output.write(contentsOf: toc)
            try output.write(contentsOf: Data(repeating: 0, count: dataStart - toc.count))
            for entry in planned where entry.file != nil {
                guard let file = entry.file else { continue }
                let expectedOffset = UInt64(entry.dataOffsetBlocks) * 512
                if output.offsetInFile < expectedOffset {
                    try output.write(contentsOf: Data(repeating: 0, count: Int(expectedOffset - output.offsetInFile)))
                } else if output.offsetInFile > expectedOffset {
                    throw WriterError.invalidFile("RPF7 output cursor exceeded a planned member offset.")
                }
                #if os(iOS) || os(macOS)
                let scoped = file.input.sourceURL.startAccessingSecurityScopedResource()
                defer { if scoped { file.input.sourceURL.stopAccessingSecurityScopedResource() } }
                #endif
                let input = try FileHandle(forReadingFrom: file.input.sourceURL)
                defer { try? input.close() }
                var copied: UInt64 = 0
                // One autorelease pool per chunk: on Darwin each FileHandle read is autoreleased.
                while try rpfWriterPool({ () throws -> Bool in
                    var chunk = try input.read(upToCount: 1_048_576) ?? Data()
                    if chunk.isEmpty { return false }
                    if copied == 0, file.isResource, file.size >= 0xFF_FFFF {
                        // Large resources keep their real size in these header bytes.
                        for (index, shift) in [(7, 0), (14, 8), (5, 16), (2, 24)] { chunk[index] = UInt8(truncatingIfNeeded: file.size >> shift) }
                    }
                    copied += UInt64(chunk.count)
                    guard copied <= file.size else { throw WriterError.invalidFile("Source file changed while RPF7 was being built.") }
                    try output.write(contentsOf: chunk)
                    return true
                }) {}
                guard copied == file.size else { throw WriterError.invalidFile("Source file changed size while RPF7 was being built.") }
                let aligned = (output.offsetInFile + 511) & ~UInt64(511)
                if aligned > output.offsetInFile {
                    try output.write(contentsOf: Data(repeating: 0, count: Int(aligned - output.offsetInFile)))
                }
            }
            try output.synchronize()
            try output.close()
            try manager.moveItem(at: stagingURL, to: outputURL)
        } catch {
            try? manager.removeItem(at: stagingURL)
            throw error
        }
    }

    private static func makeNameTable(names: Set<String>) throws -> (Data, Int, [String: Int]) {
        let ordered = names.sorted { a, b in
            if a.isEmpty { return true }; if b.isEmpty { return false }; return a < b
        }
        for shift in 0...7 {
            let alignment = 1 << shift
            var table = Data(), offsets = [String: Int](), valid = true
            for name in ordered {
                let remainder = table.count % alignment
                if remainder != 0 { table.append(Data(repeating: 0, count: alignment - remainder)) }
                let offset = table.count
                if offset / alignment > Int(UInt16.max) { valid = false; break }
                offsets[name] = offset
                table.append(contentsOf: name.utf8); table.append(0)
            }
            if valid && table.count <= 0x0FFF_FFFF { return (table, shift, offsets) }
        }
        throw WriterError.limit("The RPF7 name table exceeds the 16-bit name-offset range even with the supported shift field.")
    }
}

private extension Data {
    mutating func appendU16LE(_ value: UInt16) {
        append(UInt8(value & 0xFF)); append(UInt8((value >> 8) & 0xFF))
    }
    mutating func appendU24LE(_ value: UInt32) {
        append(UInt8(value & 0xFF)); append(UInt8((value >> 8) & 0xFF)); append(UInt8((value >> 16) & 0xFF))
    }
    mutating func appendU32LE(_ value: UInt32) {
        append(UInt8(value & 0xFF)); append(UInt8((value >> 8) & 0xFF)); append(UInt8((value >> 16) & 0xFF)); append(UInt8((value >> 24) & 0xFF))
    }
    func readU32LE(_ offset: Int) -> UInt32 {
        guard count >= offset + 4 else { return 0 }
        return UInt32(self[offset]) | UInt32(self[offset+1]) << 8 | UInt32(self[offset+2]) << 16 | UInt32(self[offset+3]) << 24
    }
}

/// The writer is also built on its own (Tests/test_rpf7_reader_runtime.sh), so it keeps its own pool helper.
@inline(__always)
fileprivate func rpfWriterPool<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(ObjectiveC)
    return try autoreleasepool(invoking: body)
    #else
    return try body()
    #endif
}
