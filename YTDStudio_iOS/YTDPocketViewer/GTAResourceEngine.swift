import Foundation

// GTA V RSC7 resource engine (Foundation-only; runtime-tested by Tests/test_engines_runtime.sh).
//
// What is parsed, and on what evidence:
//  * RSC7 header (magic, version, system/graphics page flags) and the raw-DEFLATE body: verified on
//    every bundled sample (.ytd v13, .ydr v165, .ybn v43, .ytyp v2).
//  * Embedded texture dictionaries in .ydr/.ydd/.yft/.ypt: located by YTDDocument's validated scan
//    (pointer checks + joaat name hash per texture).
//  * Metadata resources (.ytyp/.ymap/.ymt/.ymf, version 2): the "meta" header at +0x10 (0x50524430),
//    its structure infos, enum infos and data blocks. Field names/offsets/types are read from the
//    schema the file itself carries; names are resolved by case-sensitive joaat of known names.
//    Verified against michael_de_santa.ytyp (CMapTypes + CBaseArchetypeDef, 17 fields).
//  * Bounds (.ybn): root bound type byte and bounding box at the header offsets that are consistent
//    with the bundled michael_de_santa.ybn (type 10 = composite in the public CodeWalker naming).
//  Everything else is reported as raw structure (pointer census, embedded strings) and preserved.

struct RSC7Header: Equatable {
    let version: UInt32
    let systemFlags: UInt32
    let graphicsFlags: UInt32
    var systemSize: Int { YTDDocument.resourceSizeFromFlags(systemFlags) }
    var graphicsSize: Int { YTDDocument.resourceSizeFromFlags(graphicsFlags) }
    var virtualSize: Int { systemSize + graphicsSize }

    static func read(_ data: Data) -> RSC7Header? {
        guard data.count >= 16, data.prefix(4) == Data("RSC7".utf8),
              let v = try? data.u32(4), let s = try? data.u32(8), let g = try? data.u32(12) else { return nil }
        return RSC7Header(version: v, systemFlags: s, graphicsFlags: g)
    }

    static func read(url: URL) -> RSC7Header? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        return (try? h.read(upToCount: 16)).flatMap { read($0) }
    }
}

/// Resource kinds by extension. `expectedVersions` are the RSC7 versions GTA V (PC/Legacy) uses; only
/// 13, 165, 43 and 2 were seen in bundled samples, the others follow public CodeWalker sources and a
/// mismatch is reported as a warning, never as an error.
enum GTAResourceKind: String, CaseIterable {
    case ytd, ydr, ydd, yft, ybn, ymap, ytyp, ycd, ypt, ynv, ynd, yld, ymt, ymf, yed, yvr, ywr, ypdb, yfd

    var title: String {
        switch self {
        case .ytd: return "Texture dictionary"
        case .ydr: return "Drawable (model)"
        case .ydd: return "Drawable dictionary"
        case .yft: return "Fragment (breakable model / vehicle)"
        case .ybn: return "Bounds (collision)"
        case .ymap: return "Map placements"
        case .ytyp: return "Archetype definitions"
        case .ycd: return "Clip (animation) dictionary"
        case .ypt: return "Particle effects"
        case .ynv: return "Navigation mesh"
        case .ynd: return "Path nodes"
        case .yld: return "Cloth"
        case .ymt: return "Metadata"
        case .ymf: return "Manifest metadata"
        case .yed: return "Expression dictionary"
        case .yvr: return "Vehicle record"
        case .ywr: return "Waypoint record"
        case .ypdb: return "Pose matcher database"
        case .yfd: return "Frame filter dictionary"
        }
    }

    var expectedVersions: Set<UInt32> {
        switch self {
        case .ytd: return [13]
        case .ydr, .ydd: return [165]
        case .yft: return [162]
        case .ybn: return [43]
        case .ymap, .ytyp, .ymt, .ymf: return [2]
        case .ycd: return [46]
        case .ypt: return [68]
        case .ynv: return [2]
        case .ynd: return [1]
        case .yld: return [8]
        case .yed: return [25]
        case .yvr, .ywr: return [1]
        case .ypdb: return [2]
        case .yfd: return [4]
        }
    }

    var isMetadata: Bool { [.ymap, .ytyp, .ymt, .ymf].contains(self) }
    var mayEmbedTextures: Bool { [.ydr, .ydd, .yft, .ypt].contains(self) }
    /// Editing this kind blindly could break gameplay (collision, navigation, animation): never auto-modified.
    var isSafetyCritical: Bool { [.ybn, .ynv, .ynd, .ycd, .yld, .yed].contains(self) }

    init?(url: URL) { self.init(rawValue: url.pathExtension.lowercased()) }
}

/// Self-describing PSO/RBF "meta" resource (.ytyp/.ymap/.ymt/.ymf, RSC7 version 2).
struct MetaDocument {
    enum DataType: UInt8 {
        case boolean = 0x01, structure = 0x05, structurePointer = 0x07, signedByte = 0x10, unsignedByte = 0x11
        case signedShort = 0x12, unsignedShort = 0x13, signedInt = 0x14, unsignedInt = 0x15
        case float = 0x21, floatXYZ = 0x33, floatXYZW = 0x34, arrayOfChars = 0x40, charPointer = 0x44
        case hash = 0x4A, arrayOfBytes = 0x50, array = 0x52, dataBlockPointer = 0x59
        case byteEnum = 0x60, intEnum = 0x62, intFlags1 = 0x63, shortFlags = 0x64, intFlags2 = 0x65
    }

    struct Entry {
        let nameHash: UInt32, offset: Int, rawType: UInt8, referenceIndex: Int, referenceKey: UInt32
        var type: DataType? { DataType(rawValue: rawType) }
        var name: String { MetaNames.name(nameHash) }
        var isArrayInfo: Bool { nameHash == 0x100 }
    }
    struct StructureInfo { let nameHash: UInt32, key: UInt32, length: Int, entries: [Entry]; var name: String { MetaNames.name(nameHash) } }
    struct DataBlock { let nameHash: UInt32, length: Int, offset: Int; var name: String { MetaNames.name(nameHash) } }

    /// A decoded value. Unknown or opaque types stay as raw bytes.
    indirect enum Value: CustomStringConvertible {
        case bool(Bool), int(Int64), float(Float), vector([Float]), hash(UInt32), structure(String, [(String, Value)])
        case array([Value]), raw(Data), null
        var description: String {
            switch self {
            case .bool(let b): return b ? "true" : "false"
            case .int(let i): return String(i)
            case .float(let f): return String(format: "%.4g", f)
            case .vector(let v): return "(" + v.map { String(format: "%.4g", $0) }.joined(separator: ", ") + ")"
            case .hash(let h): return h == 0 ? "0" : MetaNames.assetName(h)
            case .structure(let n, let f): return "\(n) { " + f.map { "\($0.0): \($0.1)" }.joined(separator: ", ") + " }"
            case .array(let a): return "[" + a.map(\.description).joined(separator: ", ") + "]"
            case .raw(let d): return "<\(d.count) bytes>"
            case .null: return "null"
            }
        }
    }

    let header: RSC7Header
    let originalFile: Data
    let resource: Data
    let rootBlockIndex: Int
    let structures: [StructureInfo]
    let enumCount: Int
    let blocks: [DataBlock]

    static let metaMagic: UInt32 = 0x5052_4430

    init(data: Data) throws {
        guard let h = RSC7Header.read(data) else { throw YTDError("Not an RSC7 resource.") }
        guard h.version == 2 else { throw YTDError("Metadata resources are RSC7 version 2; this file is version \(h.version).") }
        guard h.virtualSize > 0, h.virtualSize <= StudioMemory.maxInMemoryResourceBytes else { throw YTDError("Resource size is invalid or too large to edit in memory.") }
        let res = try YTDDocument.inflateRaw(data.subdata(in: 16..<data.count))
        guard res.count == h.virtualSize else { throw YTDError("Inflated size does not match the RSC7 page flags.") }
        guard try res.u32(0x10) == Self.metaMagic else { throw YTDError("Missing meta header (expected 0x50524430 at +0x10).") }
        let sys = h.systemSize
        func off(_ p: UInt64) throws -> Int { try YTDDocument.systemOffset(p, limit: sys) }
        let root = Int(try res.u32(0x1C))
        let sCount = Int(try res.u16(0x48)), eCount = Int(try res.u16(0x4A)), bCount = Int(try res.u16(0x4C))
        guard sCount <= 4096, eCount <= 4096, bCount > 0, bCount <= 65535 else { throw YTDError("Meta header counts are out of range.") }
        var structures: [StructureInfo] = []
        if sCount > 0 {
            let si = try off(try res.u64(0x20))
            for i in 0..<sCount {
                let b = si + i * 32
                let n = try res.u32(b), k = try res.u32(b + 4)
                let ep = try res.u64(b + 0x10), len = Int(try res.u32(b + 0x18)), ec = Int(try res.u16(b + 0x1E))
                guard ec <= 1024 else { throw YTDError("Structure \(i) has too many entries.") }
                var entries: [Entry] = []
                if ec > 0 {
                    let eo = try off(ep)
                    for e in 0..<ec {
                        let q = eo + e * 16
                        guard q + 16 <= sys else { throw YTDError("Structure entry outside system segment.") }
                        let ref = Int(Int16(bitPattern: try res.u16(q + 10)))
                        entries.append(Entry(nameHash: try res.u32(q), offset: Int(Int32(bitPattern: try res.u32(q + 4))),
                                             rawType: res[q + 8], referenceIndex: ref, referenceKey: try res.u32(q + 12)))
                    }
                }
                for e in entries where !e.isArrayInfo {
                    guard e.offset >= 0, e.offset < max(1, len) else { throw YTDError("Field \(e.name) lies outside structure \(MetaNames.name(n)).") }
                }
                structures.append(StructureInfo(nameHash: n, key: k, length: len, entries: entries))
            }
        }
        let bo = try off(try res.u64(0x30))
        var blocks: [DataBlock] = []
        for i in 0..<bCount {
            let q = bo + i * 16
            let n = try res.u32(q), len = Int(Int32(bitPattern: try res.u32(q + 4)))
            let p = try res.u64(q + 8)
            let o = try off(p)
            guard len >= 0, o + len <= sys else { throw YTDError("Data block \(i) extends beyond the system segment.") }
            blocks.append(DataBlock(nameHash: n, length: len, offset: o))
        }
        guard root >= 1, root <= blocks.count else { throw YTDError("Root block index \(root) is out of range.") }
        header = h; originalFile = data; resource = res; rootBlockIndex = root
        self.structures = structures; enumCount = eCount; self.blocks = blocks
    }

    func structure(named hash: UInt32) -> StructureInfo? { structures.first { $0.nameHash == hash } }
    var rootBlock: DataBlock { blocks[rootBlockIndex - 1] }

    /// Meta pointers: low 12 bits = 1-based block index, bits 12..31 = byte offset in that block.
    func resolve(_ pointer: UInt64) -> (block: Int, offset: Int)? {
        let index = Int(pointer & 0xFFF) - 1, offset = Int((pointer >> 12) & 0xFFFFF)
        guard index >= 0, index < blocks.count, offset <= blocks[index].length else { return nil }
        return (index, offset)
    }

    /// Decodes one structure instance (depth-limited, so cyclic or hostile files cannot recurse forever).
    func decode(structure s: StructureInfo, at absolute: Int, depth: Int = 0) -> Value {
        guard depth < 8, absolute >= 0, absolute + s.length <= resource.count else { return .null }
        var fields: [(String, Value)] = []
        for e in s.entries where !e.isArrayInfo {
            fields.append((e.name, decode(entry: e, in: s, at: absolute + e.offset, depth: depth)))
        }
        return .structure(s.name, fields)
    }

    private func decode(entry e: Entry, in s: StructureInfo, at o: Int, depth: Int) -> Value {
        func u(_ n: Int) -> UInt64? {
            guard o >= 0, o + n <= resource.count else { return nil }
            var v: UInt64 = 0
            for i in 0..<n { v |= UInt64(resource[o + i]) << UInt64(8 * i) }
            return v
        }
        guard let type = e.type else { return .raw(Data()) }
        switch type {
        case .boolean: return u(1).map { .bool($0 != 0) } ?? .null
        case .signedByte, .unsignedByte, .byteEnum: return u(1).map { .int(Int64($0)) } ?? .null
        case .signedShort, .unsignedShort, .shortFlags: return u(2).map { .int(Int64($0)) } ?? .null
        case .signedInt: return u(4).map { .int(Int64(Int32(bitPattern: UInt32($0)))) } ?? .null
        case .unsignedInt, .intEnum, .intFlags1, .intFlags2: return u(4).map { .int(Int64($0)) } ?? .null
        case .float: return u(4).map { .float(Float(bitPattern: UInt32($0))) } ?? .null
        case .floatXYZ, .floatXYZW:
            let n = type == .floatXYZ ? 3 : 4
            guard o + n * 4 <= resource.count else { return .null }
            return .vector((0..<n).compactMap { i in (try? resource.u32(o + i * 4)).map { Float(bitPattern: $0) } })
        case .hash: return u(4).map { .hash(UInt32($0)) } ?? .null
        case .structure:
            guard let inner = structure(named: e.referenceKey) else { return .raw(Data()) }
            return decode(structure: inner, at: o, depth: depth + 1)
        case .structurePointer:
            guard let p = u(8), let r = resolve(p) else { return .null }
            let target = blocks[r.block]
            guard let inner = structure(named: target.nameHash) else { return .raw(Data()) }
            return decode(structure: inner, at: target.offset + r.offset, depth: depth + 1)
        case .array:
            guard let p = u(8), let count = try? resource.u16(o + 8) else { return .null }
            guard count > 0 else { return .array([]) }
            guard let r = resolve(p), e.referenceIndex >= 0, e.referenceIndex < s.entries.count else { return .raw(Data()) }
            let info = s.entries[e.referenceIndex]
            let base = blocks[r.block].offset + r.offset
            let limit = min(Int(count), 512)
            switch info.type {
            case .structurePointer?:
                return .array((0..<limit).map { decode(entry: info, in: s, at: base + $0 * 16, depth: depth + 1) })
            case .structure?:
                guard let inner = structure(named: info.referenceKey) else { return .raw(Data()) }
                return .array((0..<limit).map { decode(structure: inner, at: base + $0 * inner.length, depth: depth + 1) })
            case .hash?:
                return .array((0..<limit).compactMap { i in (try? resource.u32(base + i * 4)).map { Value.hash($0) } })
            default:
                return .raw(Data())
            }
        default: return .raw(Data())
        }
    }

    /// Every instance of every data block, decoded with the file's own schema.
    func decodedBlocks() -> [(block: DataBlock, values: [Value])] {
        blocks.map { b in
            guard let s = structure(named: b.nameHash), s.length > 0 else { return (b, []) }
            let n = min(b.length / s.length, 4096)
            return (b, (0..<n).map { decode(structure: s, at: b.offset + $0 * s.length) })
        }
    }

    /// Asset references: hash fields whose names say what they point at.
    func dependencies() -> [MetaDependency] {
        var out: [MetaDependency] = []
        for b in blocks {
            guard let s = structure(named: b.nameHash), s.length > 0 else { continue }
            for i in 0..<min(b.length / s.length, 65536) {
                let base = b.offset + i * s.length
                for e in s.entries where e.type == .hash {
                    guard let role = MetaDependency.Role(fieldName: e.name),
                          let h = try? resource.u32(base + e.offset), h != 0 else { continue }
                    out.append(MetaDependency(role: role, hash: h, owner: s.name))
                }
            }
        }
        return out
    }

    // MARK: Safe in-place edits

    enum EditValue { case float(Float), uint32(UInt32), hash(UInt32) }

    /// Absolute resource offset of `field` in instance `index` of block `blockIndex`, with its type.
    func location(block blockIndex: Int, instance index: Int, field: String) throws -> (Int, DataType) {
        guard blockIndex >= 0, blockIndex < blocks.count else { throw YTDError("No such data block.") }
        let b = blocks[blockIndex]
        guard let s = structure(named: b.nameHash), s.length > 0 else { throw YTDError("Block \(b.name) has no structure schema.") }
        guard index >= 0, (index + 1) * s.length <= b.length else { throw YTDError("Instance \(index) is outside block \(b.name).") }
        guard let e = s.entries.first(where: { $0.name == field && !$0.isArrayInfo }), let t = e.type else {
            throw YTDError("Structure \(s.name) has no field \(field).")
        }
        return (b.offset + index * s.length + e.offset, t)
    }

    /// Writes scalar values in place (layout, pointers and sizes never change), recompresses the
    /// resource with the original header, re-parses it and checks that exactly the edited bytes differ.
    func applying(_ edits: [(block: Int, instance: Int, field: String, value: EditValue)]) throws -> Data {
        var res = resource
        var touched: [Range<Int>] = []
        for edit in edits {
            let (o, t) = try location(block: edit.block, instance: edit.instance, field: edit.field)
            switch (edit.value, t) {
            case (.float(let f), .float): res.writeUInt32LE(f.bitPattern, at: o)
            case (.uint32(let v), .unsignedInt), (.uint32(let v), .intFlags1), (.uint32(let v), .intFlags2), (.uint32(let v), .intEnum):
                res.writeUInt32LE(v, at: o)
            case (.hash(let h), .hash): res.writeUInt32LE(h, at: o)
            default: throw YTDError("Field \(edit.field) has type \(t); that value kind cannot be written to it.")
            }
            touched.append(o..<(o + 4))
        }
        var file = Data(originalFile.prefix(16))
        file.append(try YTDDocument.deflateRaw(res))
        let check = try MetaDocument(data: file)
        guard check.resource.count == resource.count, check.blocks.count == blocks.count else { throw YTDError("Rebuilt metadata failed validation.") }
        for i in 0..<resource.count where check.resource[i] != resource[i] {
            guard touched.contains(where: { $0.contains(i) }) else { throw YTDError("Rebuild changed bytes outside the edited fields.") }
        }
        return file
    }
}

struct MetaDependency: Hashable {
    enum Role: String { case textureDictionary, drawable, drawableDictionary, physicsDictionary, clipDictionary, archetype, asset, parentMap
        init?(fieldName: String) {
            switch fieldName {
            case "textureDictionary": self = .textureDictionary
            case "drawableDictionary": self = .drawableDictionary
            case "physicsDictionary": self = .physicsDictionary
            case "clipDictionary": self = .clipDictionary
            case "archetypeName": self = .archetype
            case "assetName": self = .asset
            case "parent": self = .parentMap
            default: return nil
            }
        }
        /// File extensions a reference of this role resolves to.
        var extensions: [String] {
            switch self {
            case .textureDictionary: return ["ytd"]
            case .drawableDictionary: return ["ydd"]
            case .physicsDictionary: return ["ybn"]
            case .clipDictionary: return ["ycd"]
            case .archetype, .drawable, .asset: return ["ydr", "yft", "ydd"]
            case .parentMap: return ["ymap"]
            }
        }
    }
    let role: Role, hash: UInt32, owner: String
}

/// Known metadata names, hashed case-sensitively at first use. Unknown hashes print as 0x........
enum MetaNames {
    static let known: [String] = [
        "CMapTypes", "CBaseArchetypeDef", "CTimeArchetypeDef", "CMloArchetypeDef", "CMapData", "CEntityDef", "CMloInstanceDef",
        "CCompositeEntityType", "CBlockDesc", "CCarGen", "CTimeCycleModifier", "CLODLight", "CDistantLODLight", "CMloRoomDef",
        "CMloPortalDef", "CMloEntitySet", "CMloTimeCycleModifier", "CExtensionDefParticleEffect", "CExtensionDefLightEffect",
        "CExtensionDefAudioEmitter", "CExtensionDefSpawnPoint", "CExtensionDefDoor", "CExtensionDefLadder", "CPedPropInfo",
        "CPedVariationInfo", "CComponentInfo", "CPVComponentData", "CPVDrawblData", "CPVTextureData", "CAnchorProps",
        "CPedPropMetaData", "CPedPropTexData", "CPackFileMetaData", "CMapDataGroup", "CImapDependency", "CImapDependencies",
        "CItypDependencies", "CHDTxdAssetBinding", "CMapTypes", "rage__fwInstancedMapData", "rage__fwGrassInstanceListDef",
        "STRING", "ARRAYINFO",
        // fields
        "lodDist", "flags", "specialAttribute", "bbMin", "bbMax", "bsCentre", "bsRadius", "hdTextureDist", "name",
        "textureDictionary", "clipDictionary", "drawableDictionary", "physicsDictionary", "assetType", "assetName", "extensions",
        "archetypes", "dependencies", "compositeEntityTypes", "parent", "contentFlags", "streamingExtentsMin",
        "streamingExtentsMax", "entitiesExtentsMin", "entitiesExtentsMax", "entities", "containerLods", "boxOccluders",
        "occludeModels", "physicsDictionaries", "instancedData", "timeCycleModifiers", "carGenerators", "LODLightsSOA",
        "DistantLODLightsSOA", "block", "archetypeName", "guid", "position", "rotation", "scaleXY", "scaleZ", "parentIndex",
        "childLodDist", "lodLevel", "numChildren", "priorityLevel", "ambientOcclusionMultiplier", "artificialAmbientOcclusion",
        "tintValue", "version", "owner", "exportedBy", "time", "imapName", "itypDepArray", "packFileName", "txdName", "targetAsset",
        "rooms", "portals", "entitySets", "mloFlags", "activityName", "startTime", "endTime", "orientX", "orientY", "perpendicularLength",
        "carModel", "popGroup", "livery", "bodyColorRemap1", "bodyColorRemap2", "bodyColorRemap3", "bodyColorRemap4",
    ]
    static let table: [UInt32: String] = {
        var t: [UInt32: String] = [:]
        for n in known { t[StudioHash.joaat(n)] = n }
        return t
    }()
    static func name(_ hash: UInt32) -> String {
        if hash == 0x100 { return "ARRAYINFO" }
        return table[hash] ?? String(format: "0x%08X", hash)
    }
    /// Asset hashes (lowercased joaat) resolved through names registered by the caller (e.g. file names in a mod).
    private final class Registry: @unchecked Sendable {
        let lock = NSLock(); var names: [UInt32: String] = [:]
    }
    private static let registry = Registry()
    static func register(assetNames names: [String]) {
        registry.lock.lock(); defer { registry.lock.unlock() }
        for n in names { registry.names[YTDDocument.joaat(n)] = n.lowercased() }
    }
    static func assetName(_ hash: UInt32) -> String {
        registry.lock.lock(); defer { registry.lock.unlock() }
        return registry.names[hash] ?? String(format: "0x%08X", hash)
    }
}

/// One inspected resource: header facts plus whatever the format-specific parsers could prove.
struct ResourceInspection {
    var kind: GTAResourceKind?
    var header: RSC7Header?
    var fileBytes: Int64 = 0
    var warnings: [String] = []
    var facts: [(String, String)] = []
    var embeddedTextures: [YTDTexture] = []
    var dependencies: [MetaDependency] = []
    var strings: [String] = []
    var estimatedTextureGPUBytes: Int { embeddedTextures.reduce(0) { $0 + ($1.estimatedGPUBytes ?? $1.data.count) } }
}

enum GTAResourceInspector {
    static func inspect(_ url: URL) -> ResourceInspection {
        var r = ResourceInspection()
        r.kind = GTAResourceKind(url: url)
        r.fileBytes = StudioFiles.size(url)
        guard let h = RSC7Header.read(url: url) else {
            r.warnings.append("No RSC7 signature: not a compiled GTA V resource (it may be XML/OpenFormats, encrypted, or a different container). Preserved as-is.")
            return r
        }
        r.header = h
        r.facts.append(("RSC7 version", String(h.version)))
        r.facts.append(("System segment", ByteCountFormatter.string(fromByteCount: Int64(h.systemSize), countStyle: .memory)))
        r.facts.append(("Graphics segment", ByteCountFormatter.string(fromByteCount: Int64(h.graphicsSize), countStyle: .memory)))
        if let k = r.kind, !k.expectedVersions.contains(h.version) {
            r.warnings.append("Version \(h.version) is not the usual \(k.expectedVersions.sorted().map(String.init).joined(separator: "/")) for .\(k.rawValue). The file may come from a different game build; it is preserved unchanged.")
        }
        guard h.virtualSize > 0, h.virtualSize <= StudioMemory.maxInMemoryResourceBytes else {
            r.warnings.append("Resource is \(h.virtualSize) bytes when inflated; above the safe in-memory limit (\(StudioMemory.maxInMemoryResourceBytes) bytes) on this device. Header only.")
            return r
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), data.count > 16,
              let res = try? YTDDocument.inflateRaw(data.subdata(in: 16..<data.count)) else {
            r.warnings.append("The DEFLATE body could not be inflated: the file is damaged or uses a different compression.")
            return r
        }
        if res.count != h.virtualSize { r.warnings.append("Inflated size \(res.count) differs from the page-flag size \(h.virtualSize).") }
        r.facts.append(("Integrity", res.count == h.virtualSize ? "Body inflates to exactly the declared size" : "Size mismatch"))
        let sys = min(h.systemSize, res.count)

        // Pointer census: how many aligned 64-bit words are valid system/graphics pointers.
        var sysPtrs = 0, gfxPtrs = 0, o = 0
        while o + 8 <= sys {
            if let p = try? res.u64(o) {
                if p >= 0x5000_0000 && p < 0x5000_0000 + UInt64(h.systemSize) { sysPtrs += 1 }
                else if h.graphicsSize > 0 && p >= 0x6000_0000 && p < 0x6000_0000 + UInt64(h.graphicsSize) { gfxPtrs += 1 }
            }
            o += 8
        }
        r.facts.append(("Pointers", "\(sysPtrs) system, \(gfxPtrs) graphics"))
        r.strings = printableStrings(res.prefix(sys), limit: 400)

        if r.kind?.mayEmbedTextures == true || YTDDocument.embeddedTextureVersions.contains(h.version) || h.version == 13 {
            if let doc = try? YTDDocument.open(url: url, data: data, allowEmbedded: true) {
                r.embeddedTextures = doc.textures
                r.facts.append(("Texture dictionaries", "\(doc.dictionaryOffsets.count) (\(doc.textures.count) textures)"))
            } else if r.kind?.mayEmbedTextures == true {
                r.facts.append(("Embedded textures", "none found"))
            }
        }
        if h.version == 2, let meta = try? MetaDocument(data: data) {
            r.facts.append(("Meta root", meta.rootBlock.name))
            r.facts.append(("Meta schema", "\(meta.structures.count) structures, \(meta.enumCount) enums, \(meta.blocks.count) data blocks"))
            r.dependencies = meta.dependencies()
            for (block, values) in meta.decodedBlocks() where !values.isEmpty && block.name != "STRING" {
                r.facts.append(("\(block.name) ×\(values.count)", String(values[0].description.prefix(600))))
            }
        }
        if r.kind == .ybn || h.version == 43, sys >= 0x60, let t = res.count > 0x10 ? res[0x10] : nil {
            let names: [UInt8: String] = [0: "sphere", 1: "capsule", 3: "box", 4: "geometry", 8: "BVH geometry", 10: "composite", 12: "disc", 13: "cylinder", 15: "cloth"]
            func f(_ at: Int) -> Float { Float(bitPattern: (try? res.u32(at)) ?? 0) }
            r.facts.append(("Root bound", "type \(t)" + (names[t].map { " (\($0))" } ?? "")))
            r.facts.append(("Bounding sphere radius", String(format: "%.3f", f(0x14))))
            r.facts.append(("Bounding box", String(format: "(%.3f, %.3f, %.3f) – (%.3f, %.3f, %.3f)", f(0x30), f(0x34), f(0x38), f(0x20), f(0x24), f(0x28))))
            r.facts.append(("Collision editing", "read-only: collision is never modified automatically"))
        }
        return r
    }

    static func printableStrings(_ d: Data, minLength: Int = 5, limit: Int) -> [String] {
        var out: [String] = [], seen = Set<String>(), run: [UInt8] = []
        func flush() {
            if run.count >= minLength, let s = String(bytes: run, encoding: .ascii), seen.insert(s).inserted { out.append(s) }
            run.removeAll(keepingCapacity: true)
        }
        for b in d {
            if b >= 0x20 && b < 0x7F { run.append(b) } else { flush(); if out.count >= limit { break } }
        }
        flush()
        return Array(out.prefix(limit))
    }
}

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
