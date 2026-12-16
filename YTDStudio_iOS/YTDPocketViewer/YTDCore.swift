import Foundation
#if canImport(UIKit)
import UIKit
typealias YTDPreviewImage = UIImage
#else
/// Linux/test builds have no image type; previews are simply absent there.
struct YTDPreviewImage {}
#endif

// Foundation-only core of the RSC7 texture dictionary parser.
// It is shared by the app (iOS) and by Tests/test_engines_runtime.sh (Linux/macOS swiftc), so the
// parse -> modify -> rebuild -> re-parse cycle is exercised outside Xcode too.
//
// Layout facts used here were verified against the bundled real samples
// (SampleFiles/*.ytd, Michael_De_Santa_Character/*):
//   pgDictionary  +0x20 hash array ptr, +0x28 u16 count, +0x30 texture ptr array, +0x38 u16 count
//   grcTexture    +0x28 name ptr, +0x50 u16 width, +0x52 height, +0x54 depth, +0x56 stride,
//                 +0x58 u32 format, +0x5D u8 mip count, +0x70 graphics data ptr
//   name hashes   joaat(lowercased name), stored in the same order as the texture pointers.

struct YTDTexture: Identifiable {
    let id: Int
    let name: String
    let width: Int
    let height: Int
    let depth: Int
    let stride: Int
    let format: UInt32
    let mipLevels: Int
    let data: Data
    let graphicsDataOffset: Int
    let metadataOffset: Int
    let preview: YTDPreviewImage?
    /// System-segment offset of the dictionary this texture belongs to (0 for a plain YTD).
    var dictionaryOffset: Int = 0

    /// Heuristic: BC5/ATI2 storage, or a conventional normal-map name suffix.
    var isLikelyNormalMap: Bool {
        let n = name.lowercased()
        return format == 0x32495441 || ["_n", "_nm", "_nrm", "_normal", "_bump"].contains { n.hasSuffix($0) }
    }

    /// Conventional GTA V specular-map suffix (heuristic, used only for default policy suggestions).
    var isLikelySpecularMap: Bool {
        let n = name.lowercased()
        return ["_s", "_spec", "_specular"].contains { n.hasSuffix($0) }
    }

    var formatName: String { TextureFormatInfo.name(format) }

    /// Bytes the GPU needs for this texture as stored (all mip levels), when the layout is known.
    var estimatedGPUBytes: Int? { TextureFormatInfo.chainBytes(format: format, width: width, height: height, mips: mipLevels) }
}

/// Format codes as they appear in GTA V (PC/Legacy) grcTexture headers: D3DFORMAT numbers or FourCCs.
/// Only codes whose storage layout is known are listed; everything else is reported raw and preserved.
enum TextureFormatInfo {
    static func name(_ format: UInt32) -> String {
        switch format {
        case 0x31545844: return "DXT1 / BC1"
        case 0x33545844: return "DXT3 / BC2"
        case 0x35545844: return "DXT5 / BC3"
        case 0x20374342: return "BC7"
        case 0x31495441: return "ATI1 / BC4"
        case 0x32495441: return "ATI2 / BC5"
        case 21: return "A8R8G8B8"
        case 22: return "X8R8G8B8"
        case 23: return "R5G6B5"
        case 24: return "X1R5G5B5"
        case 25: return "A1R5G5B5"
        case 26: return "A4R4G4B4"
        case 28: return "A8"
        case 31: return "A2B10G10R10"
        case 32: return "A8B8G8R8"
        case 50: return "L8"
        case 51: return "A8L8"
        default:
            let bytes = [0, 8, 16, 24].map { UInt8((format >> UInt32($0)) & 0xFF) }
            if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }), let s = String(bytes: bytes, encoding: .ascii) {
                return String(format: "Unknown FourCC '%@' (0x%08X)", s, format)
            }
            return String(format: "Unknown (0x%08X)", format)
        }
    }

    /// Storage layout for formats whose size calculation is known. nil = format not handled.
    static func layout(_ format: UInt32) -> (bytesPerBlock: Int, blockCompressed: Bool)? {
        switch format {
        case 0x31545844, 0x31495441: return (8, true)                          // DXT1/BC1, ATI1/BC4
        case 0x33545844, 0x35545844, 0x32495441, 0x20374342: return (16, true) // DXT3, DXT5, ATI2/BC5, BC7
        case 21, 22, 31, 32: return (4, false)                                  // 32-bit uncompressed
        case 23, 24, 25, 26, 51: return (2, false)                              // 16-bit uncompressed
        case 28, 50: return (1, false)                                          // 8-bit (A8, L8)
        default: return nil
        }
    }

    static func levelBytes(format: UInt32, width: Int, height: Int) -> Int? {
        guard let l = layout(format) else { return nil }
        return l.blockCompressed ? ((width + 3) / 4) * ((height + 3) / 4) * l.bytesPerBlock : width * height * l.bytesPerBlock
    }

    static func chainBytes(format: UInt32, width: Int, height: Int, mips: Int) -> Int? {
        guard layout(format) != nil, width > 0, height > 0, mips > 0 else { return nil }
        var total = 0, w = width, h = height
        for _ in 0..<mips {
            total += levelBytes(format: format, width: w, height: h) ?? 0
            w = max(1, w / 2); h = max(1, h / 2)
        }
        return total
    }

    static func hasAlpha(_ format: UInt32) -> Bool {
        [0x33545844, 0x35545844, 0x20374342, 21, 25, 26, 28, 32, 51, 31].contains(format)
    }
}

struct YTDOptimizationResult {
    let data: Data
    let optimizedTextures: Int
    let skippedTextures: Int
    let originalTextureBytes: Int
    let optimizedTextureBytes: Int
    let originalFileBytes: Int
    let optimizedFileBytes: Int
    var savedTextureBytes: Int { max(0, originalTextureBytes - optimizedTextureBytes) }
    var savingsPercent: Double {
        guard originalTextureBytes > 0 else { return 0 }
        return Double(savedTextureBytes) / Double(originalTextureBytes) * 100
    }
}

struct YTDDocument {
    let version: UInt32
    let systemFlags: UInt32
    let graphicsFlags: UInt32
    let decompressedSize: Int
    let systemSize: Int
    let resourceData: Data
    let originalFile: Data
    let textures: [YTDTexture]
    let sha256: String
    let sourceURL: URL
    /// System offsets of every texture dictionary found. [0] for a YTD.
    var dictionaryOffsets: [Int] = [0]
    /// true when the textures come from dictionaries embedded in a drawable/fragment/particle resource.
    var isEmbedded: Bool { version != 13 }

    /// Resource versions that may carry embedded texture dictionaries (drawable 165, fragment 162,
    /// particle 68). Other resource kinds are never scanned.
    static let embeddedTextureVersions: Set<UInt32> = [165, 162, 68]

    static func open(url: URL, data: Data) throws -> YTDDocument {
        try open(url: url, data: data, allowEmbedded: false)
    }

    /// Opens a YTD (v13) or, with `allowEmbedded`, a YDR/YDD/YFT/YPT and collects the textures of
    /// every embedded dictionary. Embedded dictionaries are located by scanning the system segment for
    /// structures that pass the full dictionary validation, including the per-texture name hash check,
    /// so a false positive would need a valid pointer set AND matching joaat hashes.
    static func open(url: URL, data: Data, allowEmbedded: Bool) throws -> YTDDocument {
        guard data.count >= 17 else { throw YTDError("File is too short to be an RSC7 resource.") }
        guard data.prefix(4) == Data([0x52, 0x53, 0x43, 0x37]) else {
            throw YTDError("Missing RSC7 signature. This is not a supported raw GTA V YTD resource.")
        }

        let version = try data.u32(4)
        let sysFlags = try data.u32(8)
        let gfxFlags = try data.u32(12)
        let embedded = version != 13
        guard !embedded || (allowEmbedded && embeddedTextureVersions.contains(version)) else {
            throw YTDError("This build currently supports GTA V Legacy YTD version 13. Found version \(version).")
        }
        let systemSize = resourceSizeFromFlags(sysFlags)
        let graphicsSize = resourceSizeFromFlags(gfxFlags)
        guard systemSize > 0, graphicsSize > 0,
              systemSize <= 256 * 1024 * 1024,
              graphicsSize <= 256 * 1024 * 1024,
              systemSize + graphicsSize <= 256 * 1024 * 1024 else {
            if embedded && graphicsSize == 0 { throw YTDError("This resource has no graphics segment, so it carries no embedded texture data.") }
            throw YTDError("RSC7 page flags describe an invalid or oversized resource.")
        }

        let expanded = try inflateRaw(data.subdata(in: 16..<data.count))
        guard expanded.count == systemSize + graphicsSize else {
            throw YTDError("Decompressed size does not match the sizes calculated from the RSC7 page flags.")
        }

        var textures: [YTDTexture] = []
        var dictionaries: [Int] = []
        if embedded {
            for base in candidateDictionaryOffsets(expanded, systemSize: systemSize) {
                guard let found = try? parseDictionary(expanded, base: base, systemSize: systemSize, graphicsSize: graphicsSize, firstID: textures.count),
                      !found.isEmpty else { continue }
                // A texture header may only belong to one dictionary.
                let known = Set(textures.map(\.metadataOffset))
                guard found.allSatisfy({ !known.contains($0.metadataOffset) }) else { continue }
                textures += found; dictionaries.append(base)
            }
            guard !textures.isEmpty else { throw YTDError("No embedded texture dictionary was found in this resource.") }
        } else {
            textures = try parseDictionary(expanded, base: 0, systemSize: systemSize, graphicsSize: graphicsSize, firstID: 0)
            dictionaries = [0]
        }

        var doc = YTDDocument(version: version, systemFlags: sysFlags, graphicsFlags: gfxFlags,
                              decompressedSize: expanded.count, systemSize: systemSize,
                              resourceData: expanded, originalFile: data, textures: textures,
                              sha256: StudioHash.sha256Hex(data), sourceURL: url)
        doc.dictionaryOffsets = dictionaries
        return doc
    }

    /// Cheap structural pre-filter for the embedded-dictionary scan (16-byte aligned candidates).
    static func candidateDictionaryOffsets(_ d: Data, systemSize: Int) -> [Int] {
        var result: [Int] = []
        var o = 0
        func isSys(_ p: UInt64) -> Bool { p >= 0x5000_0000 && p < 0x5000_0000 + UInt64(systemSize) }
        while o + 0x40 <= systemSize {
            if let hp = try? d.u64(o + 0x20), isSys(hp),
               let tp = try? d.u64(o + 0x30), isSys(tp),
               let hc = try? d.u16(o + 0x28), let tc = try? d.u16(o + 0x38),
               hc == tc, hc > 0, hc <= 4096,
               let hcap = try? d.u16(o + 0x2A), let tcap = try? d.u16(o + 0x3A), hcap >= hc, tcap >= tc {
                result.append(o)
            }
            o += 16
        }
        return result
    }

    private static func parseDictionary(_ expanded: Data, base: Int, systemSize: Int, graphicsSize: Int, firstID: Int) throws -> [YTDTexture] {
        let hashPointer = try expanded.u64(base + 0x20)
        let hashCount = Int(try expanded.u16(base + 0x28))
        let textureListPointer = try expanded.u64(base + 0x30)
        let textureCount = Int(try expanded.u16(base + 0x38))
        guard textureCount > 0, textureCount <= 4096, hashCount == textureCount else {
            throw YTDError("Invalid YTD dictionary count or hash count.")
        }

        let hashOffset = try systemOffset(hashPointer, limit: systemSize)
        let textureListOffset = try systemOffset(textureListPointer, limit: systemSize)
        guard hashOffset + textureCount * 4 <= systemSize,
              textureListOffset + textureCount * 8 <= systemSize else {
            throw YTDError("YTD dictionary arrays extend beyond the system segment.")
        }

        var textures: [YTDTexture] = []
        var seenMetadataOffsets = Set<Int>()
        for index in 0..<textureCount {
            let texturePointer = try expanded.u64(textureListOffset + index * 8)
            let textureOffset = try systemOffset(texturePointer, limit: systemSize)
            guard textureOffset + 0x78 <= systemSize,
                  seenMetadataOffsets.insert(textureOffset).inserted else {
                throw YTDError("Texture \(index + 1) has an invalid or duplicate metadata pointer.")
            }

            let namePointer = try expanded.u64(textureOffset + 0x28)
            let nameOffset = try systemOffset(namePointer, limit: systemSize)
            let name = try expanded.cString(at: nameOffset, limit: systemSize)
            let storedHash = try expanded.u32(hashOffset + index * 4)
            guard storedHash == joaat(name) else {
                throw YTDError("Texture name hash mismatch for \(name). Parsing stopped to avoid displaying incorrect metadata.")
            }
            let width = Int(try expanded.u16(textureOffset + 0x50))
            let height = Int(try expanded.u16(textureOffset + 0x52))
            let depth = Int(try expanded.u16(textureOffset + 0x54))
            let stride = Int(try expanded.u16(textureOffset + 0x56))
            let format = try expanded.u32(textureOffset + 0x58)
            let mipLevels = Int(expanded[textureOffset + 0x5D])
            let dataPointer = try expanded.u64(textureOffset + 0x70)

            let graphicsRelativeOffset = try graphicsRelativeOffset(dataPointer, graphicsSize: graphicsSize)
            let graphicsDataOffset = systemSize + graphicsRelativeOffset
            var fullSize = TextureFormatInfo.chainBytes(format: format, width: width, height: height, mips: mipLevels) ?? 0
            let opaque = fullSize <= 0 || mipLevels <= 0 || fullSize > graphicsSize - graphicsRelativeOffset
            if opaque {
                // Size can't be computed: keep everything up to the next texture's data.
                let next = (0..<textureCount).compactMap { i -> Int? in
                    guard let p = try? expanded.u64(textureListOffset + i * 8),
                          let o = try? Self.systemOffset(p, limit: systemSize),
                          let q = try? expanded.u64(o + 0x70),
                          let r = try? Self.graphicsRelativeOffset(q, graphicsSize: graphicsSize),
                          r > graphicsRelativeOffset else { return nil }
                    return r
                }.min() ?? graphicsSize
                fullSize = next - graphicsRelativeOffset
            }
            let pixelData = expanded.subdata(in: graphicsDataOffset..<(graphicsDataOffset + fullSize))
            let baseSize = ((width + 3) / 4) * ((height + 3) / 4) * 8
            let image = format == 0x31545844 && !opaque
                ? decodeDXT1(Data(pixelData.prefix(baseSize)), width: width, height: height)
                : nil

            var texture = YTDTexture(id: firstID + index, name: name, width: width, height: height,
                                     depth: depth, stride: stride, format: format,
                                     mipLevels: mipLevels, data: pixelData,
                                     graphicsDataOffset: graphicsDataOffset, metadataOffset: textureOffset, preview: image)
            texture.dictionaryOffset = base
            textures.append(texture)
        }
        return textures
    }

    static func systemOffset(_ pointer: UInt64, limit: Int) throws -> Int {
        guard pointer >= 0x50000000 && pointer < 0x60000000 else {
            throw YTDError(String(format: "Invalid system pointer 0x%llX.", pointer))
        }
        let offset = Int(pointer & 0x0FFFFFFF)
        guard offset >= 0 && offset < limit else { throw YTDError("System pointer is outside its segment.") }
        return offset
    }

    static func graphicsRelativeOffset(_ pointer: UInt64, graphicsSize: Int) throws -> Int {
        guard pointer >= 0x60000000 && pointer < 0x70000000 else {
            throw YTDError(String(format: "Invalid graphics pointer 0x%llX.", pointer))
        }
        let offset = Int(pointer & 0x0FFFFFFF)
        guard offset >= 0 && offset < graphicsSize else { throw YTDError("Graphics pointer is outside its segment.") }
        return offset
    }

    static func resourceSizeFromFlags(_ flags: UInt32) -> Int {
        let pageCount =
            Int((flags >> 27) & 1) * 1 +
            Int((flags >> 26) & 1) * 2 +
            Int((flags >> 25) & 1) * 4 +
            Int((flags >> 24) & 1) * 8 +
            Int((flags >> 17) & 0x7F) * 16 +
            Int((flags >> 11) & 0x3F) * 32 +
            Int((flags >> 7) & 0x0F) * 64 +
            Int((flags >> 5) & 0x03) * 128 +
            Int((flags >> 4) & 0x01) * 256
        return (0x200 << Int(flags & 0x0F)) * pageCount
    }

    static func deflateRaw(_ input: Data) throws -> Data {
        var outputLength = 0
        let pointer = input.withUnsafeBytes { raw -> UnsafeMutablePointer<UInt8>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return ytd_deflate_raw(base, input.count, &outputLength)
        }
        guard let pointer, outputLength > 0, outputLength <= 256 * 1024 * 1024 else {
            throw YTDError("Raw DEFLATE compression failed.")
        }
        // Hand the zlib buffer to Data without copying it (one less full-size copy per call).
        return Data(bytesNoCopy: pointer, count: outputLength, deallocator: .custom { p, _ in ytd_free(p.assumingMemoryBound(to: UInt8.self)) })
    }

    static func inflateRaw(_ input: Data) throws -> Data {
        var outputLength = 0
        let pointer = input.withUnsafeBytes { raw -> UnsafeMutablePointer<UInt8>? in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            return ytd_inflate_raw(base, input.count, &outputLength)
        }
        guard let pointer, outputLength > 0, outputLength <= 256 * 1024 * 1024 else {
            throw YTDError("Raw DEFLATE decompression failed.")
        }
        // Hand the zlib buffer to Data without copying it (one less full-size copy per call).
        return Data(bytesNoCopy: pointer, count: outputLength, deallocator: .custom { p, _ in ytd_free(p.assumingMemoryBound(to: UInt8.self)) })
    }

    /// Decodes the top DXT1 level to RGBA8 (used for previews; also testable without UIKit).
    static func decodeDXT1RGBA(_ data: Data, width: Int, height: Int) -> [UInt8]? {
        let blocksX = (width + 3) / 4
        let blocksY = (height + 3) / 4
        guard width > 0, height > 0, data.count >= blocksX * blocksY * 8 else { return nil }
        var rgba = [UInt8](repeating: 0, count: width * height * 4)

        func color565(_ v: UInt16) -> (UInt8, UInt8, UInt8) {
            (UInt8((Int((v >> 11) & 31) * 255 + 15) / 31),
             UInt8((Int((v >> 5) & 63) * 255 + 31) / 63),
             UInt8((Int(v & 31) * 255 + 15) / 31))
        }

        data.withUnsafeBytes { raw in
            guard let bytes = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for by in 0..<blocksY {
                for bx in 0..<blocksX {
                    let p = (by * blocksX + bx) * 8
                    let c0 = UInt16(bytes[p]) | (UInt16(bytes[p + 1]) << 8)
                    let c1 = UInt16(bytes[p + 2]) | (UInt16(bytes[p + 3]) << 8)
                    let a = color565(c0), b = color565(c1)
                    var palette: [(UInt8, UInt8, UInt8, UInt8)] = [
                        (a.0,a.1,a.2,255), (b.0,b.1,b.2,255), (0,0,0,255), (0,0,0,255)
                    ]
                    if c0 > c1 {
                        palette[2] = (UInt8((2*Int(a.0)+Int(b.0))/3), UInt8((2*Int(a.1)+Int(b.1))/3), UInt8((2*Int(a.2)+Int(b.2))/3), 255)
                        palette[3] = (UInt8((Int(a.0)+2*Int(b.0))/3), UInt8((Int(a.1)+2*Int(b.1))/3), UInt8((Int(a.2)+2*Int(b.2))/3), 255)
                    } else {
                        palette[2] = (UInt8((Int(a.0)+Int(b.0))/2), UInt8((Int(a.1)+Int(b.1))/2), UInt8((Int(a.2)+Int(b.2))/2), 255)
                        palette[3] = (0,0,0,0)
                    }
                    let indices = UInt32(bytes[p+4]) | (UInt32(bytes[p+5]) << 8) |
                                  (UInt32(bytes[p+6]) << 16) | (UInt32(bytes[p+7]) << 24)
                    for py in 0..<4 {
                        for px in 0..<4 {
                            let x = bx*4+px, y = by*4+py
                            if x >= width || y >= height { continue }
                            let c = palette[Int((indices >> UInt32(2*(py*4+px))) & 3)]
                            let out = (y*width+x)*4
                            rgba[out] = c.0; rgba[out+1] = c.1; rgba[out+2] = c.2; rgba[out+3] = c.3
                        }
                    }
                }
            }
        }
        return rgba
    }

    private static func decodeDXT1(_ data: Data, width: Int, height: Int) -> YTDPreviewImage? {
        #if canImport(UIKit)
        guard let rgba = decodeDXT1RGBA(data, width: width, height: height) else { return nil }
        let provider = CGDataProvider(data: Data(rgba) as CFData)
        guard let provider, let cg = CGImage(width: width, height: height, bitsPerComponent: 8,
             bitsPerPixel: 32, bytesPerRow: width*4, space: CGColorSpaceCreateDeviceRGB(),
             bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
             provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
        #else
        return nil
        #endif
    }

    /// Jenkins one-at-a-time hash over the lowercased name (GTA V asset/texture names).
    static func joaat(_ value: String) -> UInt32 { StudioHash.joaat(value.lowercased()) }
}

struct YTDError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension Data {
    mutating func writeUInt16LE(_ value: UInt16, at offset: Int) {
        guard offset >= 0, offset + 2 <= count else { return }
        self[startIndex + offset] = UInt8(value & 0xFF)
        self[startIndex + offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    mutating func writeUInt32LE(_ value: UInt32, at offset: Int) {
        guard offset >= 0, offset + 4 <= count else { return }
        for i in 0..<4 { self[startIndex + offset + i] = UInt8((value >> UInt32(8 * i)) & 0xFF) }
    }

    func u16(_ o: Int) throws -> UInt16 {
        guard o >= 0, o + 2 <= count else { throw YTDError("Read outside resource bounds.") }
        let b = startIndex + o
        return UInt16(self[b]) | (UInt16(self[b+1]) << 8)
    }
    func u32(_ o: Int) throws -> UInt32 {
        guard o >= 0, o + 4 <= count else { throw YTDError("Read outside resource bounds.") }
        let b = startIndex + o
        return UInt32(self[b]) | (UInt32(self[b+1]) << 8) | (UInt32(self[b+2]) << 16) | (UInt32(self[b+3]) << 24)
    }
    func u64(_ o: Int) throws -> UInt64 {
        guard o >= 0, o + 8 <= count else { throw YTDError("Read outside resource bounds.") }
        let b = startIndex + o
        var v: UInt64 = 0
        for i in 0..<8 { v |= UInt64(self[b + i]) << UInt64(8 * i) }
        return v
    }
    func cString(at o: Int, limit: Int) throws -> String {
        guard o >= 0, o < limit, limit <= count else { throw YTDError("String pointer outside system segment.") }
        var end = o
        while end < limit && self[startIndex + end] != 0 { end += 1 }
        guard end < limit, let value = String(data: subdata(in: (startIndex + o)..<(startIndex + end)), encoding: .utf8), !value.isEmpty else {
            throw YTDError("Invalid or unterminated texture name.")
        }
        return value
    }
}
