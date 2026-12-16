import SwiftUI
import UniformTypeIdentifiers
import CryptoKit
import UIKit

extension UTType {
    /// Registered in Info.plist so Files and document providers can identify GTA V YTD resources.
    static let gtaYTD = UTType(exportedAs: "com.ytdstudio.gta-ytd")
}

@main
struct YTDPocketViewerApp: App {
    @StateObject private var appearance = StudioAppearance.shared
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appearance)
                .tint(appearance.accentColor)
                .preferredColorScheme(appearance.colorScheme)
        }
    }
}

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
    let preview: UIImage?

    /// Heuristic: BC5/ATI2 storage, or a conventional normal-map name suffix.
    var isLikelyNormalMap: Bool {
        let n = name.lowercased()
        return format == 0x32495441 || ["_n", "_nm", "_nrm", "_normal", "_bump"].contains { n.hasSuffix($0) }
    }

    var formatName: String {
        switch format {
        case 0x31545844: return "DXT1 / BC1"
        case 0x33545844: return "DXT3 / BC2"
        case 0x35545844: return "DXT5 / BC3"
        case 0x20374342: return "BC7"
        case 0x31495441: return "ATI1 / BC4"
        case 0x32495441: return "ATI2 / BC5"
        case 21: return "A8R8G8B8"
        case 22: return "X8R8G8B8"
        case 32: return "A8B8G8R8"
        default: return String(format: "Unknown (0x%08X)", format)
        }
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

    static func open(url: URL, data: Data) throws -> YTDDocument {
        guard data.count >= 17 else { throw YTDError("File is too short to be an RSC7 resource.") }
        guard data.prefix(4) == Data([0x52, 0x53, 0x43, 0x37]) else {
            throw YTDError("Missing RSC7 signature. This is not a supported raw GTA V YTD resource.")
        }

        let version = try data.u32(4)
        let sysFlags = try data.u32(8)
        let gfxFlags = try data.u32(12)
        guard version == 13 else {
            throw YTDError("This build currently supports GTA V Legacy YTD version 13. Found version \(version).")
        }
        let systemSize = resourceSizeFromFlags(sysFlags)
        let graphicsSize = resourceSizeFromFlags(gfxFlags)
        guard systemSize > 0, graphicsSize > 0,
              systemSize <= 256 * 1024 * 1024,
              graphicsSize <= 256 * 1024 * 1024,
              systemSize + graphicsSize <= 256 * 1024 * 1024 else {
            throw YTDError("RSC7 page flags describe an invalid or oversized resource.")
        }

        let expanded = try inflateRaw(data.subdata(in: 16..<data.count))
        guard expanded.count == systemSize + graphicsSize else {
            throw YTDError("Decompressed size does not match the sizes calculated from the RSC7 page flags.")
        }

        let hashPointer = try expanded.u64(0x20)
        let hashCount = Int(try expanded.u16(0x28))
        let textureListPointer = try expanded.u64(0x30)
        let textureCount = Int(try expanded.u16(0x38))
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
            let width = Int(try expanded.u16(textureOffset + 0x50))
            let height = Int(try expanded.u16(textureOffset + 0x52))
            let depth = Int(try expanded.u16(textureOffset + 0x54))
            let stride = Int(try expanded.u16(textureOffset + 0x56))
            let format = try expanded.u32(textureOffset + 0x58)
            let mipLevels = Int(expanded[textureOffset + 0x5D])
            let dataPointer = try expanded.u64(textureOffset + 0x70)

            let bytesPerBlock: Int
            let blockCompressed: Bool
            switch format {
            case 0x31545844, 0x31495441:
                bytesPerBlock = 8; blockCompressed = true
            case 0x33545844, 0x35545844, 0x32495441, 0x20374342:
                bytesPerBlock = 16; blockCompressed = true
            case 21, 22, 31, 32:
                bytesPerBlock = 4; blockCompressed = false
            case 23, 24, 25, 26, 51:
                bytesPerBlock = 2; blockCompressed = false
            case 28, 50:
                bytesPerBlock = 1; blockCompressed = false
            default:
                bytesPerBlock = 0; blockCompressed = false
            }

            let graphicsRelativeOffset = try graphicsRelativeOffset(dataPointer, graphicsSize: graphicsSize)
            let graphicsDataOffset = systemSize + graphicsRelativeOffset
            var fullSize = 0
            var mipW = width
            var mipH = height
            for _ in 0..<mipLevels {
                if blockCompressed {
                    fullSize += ((mipW + 3) / 4) * ((mipH + 3) / 4) * bytesPerBlock
                } else {
                    fullSize += mipW * mipH * bytesPerBlock
                }
                mipW = max(1, mipW / 2)
                mipH = max(1, mipH / 2)
            }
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

            let storedHash = try expanded.u32(hashOffset + index * 4)
            guard storedHash == joaat(name) else {
                throw YTDError("Texture name hash mismatch for \(name). Parsing stopped to avoid displaying incorrect metadata.")
            }
            textures.append(YTDTexture(id: index, name: name, width: width, height: height,
                                       depth: depth, stride: stride, format: format,
                                       mipLevels: mipLevels, data: pixelData,
                                       graphicsDataOffset: graphicsDataOffset, metadataOffset: textureOffset, preview: image))
        }

        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return YTDDocument(version: version, systemFlags: sysFlags, graphicsFlags: gfxFlags,
                           decompressedSize: expanded.count, systemSize: systemSize,
                           resourceData: expanded, originalFile: data, textures: textures,
                           sha256: digest, sourceURL: url)
    }

    func rebuildReplacing(textureID: Int, with image: UIImage) throws -> Data {
        guard let texture = textures.first(where: { $0.id == textureID }) else {
            throw YTDError("The selected texture no longer exists in this YTD.")
        }
        guard texture.format == 0x31545844 else {
            throw YTDError("This rebuild pass only replaces DXT1/BC1 textures. Other formats remain readable but are not writable yet.")
        }
        guard let baseImage = image.resizedForTexture(width: texture.width, height: texture.height) else {
            throw YTDError("Could not resize the replacement image to the original texture dimensions.")
        }

        var mipData = Data()
        var mipImage = baseImage
        var mipWidth = texture.width
        var mipHeight = texture.height
        for level in 0..<texture.mipLevels {
            guard let rgba = mipImage.rgbaPixels() else {
                throw YTDError("Could not read pixels for mip level \(level).")
            }
            mipData.append(try DXT1Encoder.encode(rgba: rgba, width: mipWidth, height: mipHeight))
            if level + 1 < texture.mipLevels {
                mipWidth = max(1, mipWidth / 2)
                mipHeight = max(1, mipHeight / 2)
                guard let next = mipImage.resizedForTexture(width: mipWidth, height: mipHeight) else {
                    throw YTDError("Could not generate mip level \(level + 1).")
                }
                mipImage = next
            }
        }

        guard mipData.count == texture.data.count,
              texture.graphicsDataOffset >= systemSize,
              texture.graphicsDataOffset + mipData.count <= resourceData.count else {
            throw YTDError("Replacement mip chain does not exactly fit the original texture allocation. Original YTD was not changed.")
        }

        var patchedResource = resourceData
        patchedResource.replaceSubrange(texture.graphicsDataOffset..<(texture.graphicsDataOffset + mipData.count),
                                        with: mipData)
        let compressed = try Self.deflateRaw(patchedResource)
        var rebuilt = Data(originalFile.prefix(16))
        rebuilt.append(compressed)

        let roundTrip = try Self.inflateRaw(rebuilt.subdata(in: 16..<rebuilt.count))
        guard roundTrip == patchedResource else {
            throw YTDError("Rebuilt YTD failed its decompression round-trip check.")
        }
        return rebuilt
    }

    func optimizeTextures(scale: Double) throws -> YTDOptimizationResult {
        guard scale >= 0.20 && scale < 1.0 else {
            throw YTDError("Choose a scale from 20% up to 95%. A 100% setting does not optimize texture dimensions.")
        }
        let candidates = textures.filter { $0.format == 0x31545844 && $0.preview != nil }
        guard !candidates.isEmpty else {
            throw YTDError("No previewable DXT1/BC1 textures were found. Other formats are not writable by this optimizer yet.")
        }

        let sortedRanges = textures.map {
            ($0.graphicsDataOffset, $0.graphicsDataOffset + $0.data.count, $0.name)
        }.sorted { $0.0 < $1.0 }
        if sortedRanges.count > 1 {
            for index in 1..<sortedRanges.count {
                if sortedRanges[index].0 < sortedRanges[index - 1].1 {
                    throw YTDError("Texture storage ranges overlap (\(sortedRanges[index - 1].2) and \(sortedRanges[index].2)). Optimization stopped to protect shared or ambiguous texture data.")
                }
            }
        }

        var patched = resourceData
        var beforeBytes = 0
        var afterBytes = 0
        var optimizedCount = 0
        let skippedCount = textures.count - candidates.count

        for texture in candidates {
            guard let sourceImage = texture.preview else { continue }
            let newWidth = max(1, Int((Double(texture.width) * scale).rounded(.down)))
            let newHeight = max(1, Int((Double(texture.height) * scale).rounded(.down)))
            guard newWidth < texture.width || newHeight < texture.height else { continue }
            guard let resized = sourceImage.resizedForTexture(width: newWidth, height: newHeight) else {
                throw YTDError("Could not resize texture \(texture.name).")
            }

            var mipData = Data()
            var mipImage = resized
            var mipWidth = newWidth
            var mipHeight = newHeight
            let maximumMipCount = Int(floor(log2(Double(max(newWidth, newHeight))))) + 1
            let outputMipCount = min(texture.mipLevels, max(1, maximumMipCount))
            for level in 0..<outputMipCount {
                guard let rgba = mipImage.rgbaPixels() else {
                    throw YTDError("Could not read pixels for \(texture.name), mip \(level).")
                }
                mipData.append(try DXT1Encoder.encode(rgba: rgba, width: mipWidth, height: mipHeight))
                if level + 1 < outputMipCount {
                    mipWidth = max(1, mipWidth / 2)
                    mipHeight = max(1, mipHeight / 2)
                    guard let next = mipImage.resizedForTexture(width: mipWidth, height: mipHeight) else {
                        throw YTDError("Could not generate mipmaps for \(texture.name).")
                    }
                    mipImage = next
                }
            }

            guard mipData.count <= texture.data.count,
                  texture.metadataOffset + 0x60 <= patched.count,
                  texture.graphicsDataOffset >= systemSize,
                  texture.graphicsDataOffset + mipData.count <= patched.count else {
                throw YTDError("The optimized data for \(texture.name) does not fit its original allocation. No output was exported.")
            }

            patched.replaceSubrange(texture.graphicsDataOffset..<(texture.graphicsDataOffset + mipData.count),
                                    with: mipData)
            patched.writeUInt16LE(UInt16(newWidth), at: texture.metadataOffset + 0x50)
            patched.writeUInt16LE(UInt16(newHeight), at: texture.metadataOffset + 0x52)
            let newStride = min(65535, ((newWidth + 3) / 4) * 8)
            patched.writeUInt16LE(UInt16(newStride), at: texture.metadataOffset + 0x56)
            patched[texture.metadataOffset + 0x5D] = UInt8(outputMipCount)

            beforeBytes += texture.data.count
            afterBytes += mipData.count
            optimizedCount += 1
        }

        guard optimizedCount > 0, afterBytes < beforeBytes else {
            throw YTDError("The selected scale did not produce a smaller supported texture set.")
        }

        let compressed = try Self.deflateRaw(patched)
        var rebuilt = Data(originalFile.prefix(16))
        rebuilt.append(compressed)
        let roundTrip = try Self.inflateRaw(rebuilt.subdata(in: 16..<rebuilt.count))
        guard roundTrip == patched else {
            throw YTDError("Optimized YTD failed its decompression round-trip check.")
        }

        return YTDOptimizationResult(data: rebuilt, optimizedTextures: optimizedCount,
                                     skippedTextures: skippedCount,
                                     originalTextureBytes: beforeBytes,
                                     optimizedTextureBytes: afterBytes,
                                     originalFileBytes: originalFile.count,
                                     optimizedFileBytes: rebuilt.count)
    }

    private static func systemOffset(_ pointer: UInt64, limit: Int) throws -> Int {
        guard pointer >= 0x50000000 && pointer < 0x60000000 else {
            throw YTDError(String(format: "Invalid system pointer 0x%llX.", pointer))
        }
        let offset = Int(pointer & 0x0FFFFFFF)
        guard offset >= 0 && offset < limit else { throw YTDError("System pointer is outside its segment.") }
        return offset
    }

    private static func graphicsRelativeOffset(_ pointer: UInt64, graphicsSize: Int) throws -> Int {
        guard pointer >= 0x60000000 && pointer < 0x70000000 else {
            throw YTDError(String(format: "Invalid graphics pointer 0x%llX.", pointer))
        }
        let offset = Int(pointer & 0x0FFFFFFF)
        guard offset >= 0 && offset < graphicsSize else { throw YTDError("Graphics pointer is outside its segment.") }
        return offset
    }

    private static func resourceSizeFromFlags(_ flags: UInt32) -> Int {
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
        let result = Data(bytes: pointer, count: outputLength)
        ytd_free(pointer)
        return result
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
        let result = Data(bytes: pointer, count: outputLength)
        ytd_free(pointer)
        return result
    }

    private static func decodeDXT1(_ data: Data, width: Int, height: Int) -> UIImage? {
        let blocksX = (width + 3) / 4
        let blocksY = (height + 3) / 4
        guard data.count >= blocksX * blocksY * 8 else { return nil }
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
        let provider = CGDataProvider(data: Data(rgba) as CFData)
        guard let provider, let cg = CGImage(width: width, height: height, bitsPerComponent: 8,
             bitsPerPixel: 32, bytesPerRow: width*4, space: CGColorSpaceCreateDeviceRGB(),
             bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
             provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cg)
    }

    private static func joaat(_ value: String) -> UInt32 {
        var hash: UInt32 = 0
        for byte in value.lowercased().utf8 {
            hash = hash &+ UInt32(byte)
            hash = hash &+ (hash << 10)
            hash ^= hash >> 6
        }
        hash = hash &+ (hash << 3)
        hash ^= hash >> 11
        hash = hash &+ (hash << 15)
        return hash
    }
}

struct YTDError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension Data {
    mutating func writeUInt16LE(_ value: UInt16, at offset: Int) {
        guard offset >= 0, offset + 2 <= count else { return }
        self[offset] = UInt8(value & 0xFF)
        self[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    func u16(_ o: Int) throws -> UInt16 {
        guard o >= 0, o + 2 <= count else { throw YTDError("Read outside resource bounds.") }
        return UInt16(self[o]) | (UInt16(self[o+1]) << 8)
    }
    func u32(_ o: Int) throws -> UInt32 {
        guard o >= 0, o + 4 <= count else { throw YTDError("Read outside resource bounds.") }
        return UInt32(self[o]) | (UInt32(self[o+1]) << 8) | (UInt32(self[o+2]) << 16) | (UInt32(self[o+3]) << 24)
    }
    func u64(_ o: Int) throws -> UInt64 {
        guard o >= 0, o + 8 <= count else { throw YTDError("Read outside resource bounds.") }
        return (0..<8).reduce(UInt64(0)) { $0 | (UInt64(self[o+$1]) << UInt64(8*$1)) }
    }
    func cString(at o: Int, limit: Int) throws -> String {
        guard o >= 0, o < limit, limit <= count else { throw YTDError("String pointer outside system segment.") }
        var end = o
        while end < limit && self[end] != 0 { end += 1 }
        guard end < limit, let value = String(data: subdata(in: o..<end), encoding: .utf8), !value.isEmpty else {
            throw YTDError("Invalid or unterminated texture name.")
        }
        return value
    }
}

/// Reads imported Files/iCloud/provider URLs while their security scope is active.
/// NSFileCoordinator gives document providers an opportunity to download or vend the file.
private func readCoordinatedFile(_ source: URL, maximumBytes: Int) throws -> Data {
    let hasSecurityScope = source.startAccessingSecurityScopedResource()
    defer {
        if hasSecurityScope { source.stopAccessingSecurityScopedResource() }
    }

    var coordinationError: NSError?
    var readResult: Result<Data, Error>?
    let coordinator = NSFileCoordinator(filePresenter: nil)
    coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { coordinatedURL in
        readResult = Result {
            let values = try coordinatedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else {
                throw YTDError("The selected item is not a regular file. Select a file rather than a folder.")
            }
            guard let size = values.fileSize, size > 0 else {
                throw YTDError("The selected file is empty or its size could not be determined.")
            }
            guard size <= maximumBytes else {
                throw YTDError("The selected file is too large (\(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))). The current import limit is \(ByteCountFormatter.string(fromByteCount: Int64(maximumBytes), countStyle: .file)).")
            }
            let data = try Data(contentsOf: coordinatedURL, options: .mappedIfSafe)
            guard !data.isEmpty, data.count <= maximumBytes else {
                throw YTDError("The file could not be read completely or exceeded the import size limit.")
            }
            return data
        }
    }

    if let coordinationError { throw coordinationError }
    guard let readResult else {
        throw YTDError("The file provider did not return readable file data.")
    }
    return try readResult.get()
}

struct ContentView: View {
    @EnvironmentObject private var appearance: StudioAppearance
    @State private var document: YTDDocument?
    @State private var selectedTexture = 0
    // One shared file picker. SwiftUI only reliably presents the LAST .fileImporter attached to a
    // view, so two separate importers made the main "Import file or archive" button do nothing.
    private enum ImporterKind { case file, image }
    @State private var importerKind: ImporterKind = .file
    @State private var showAnyImporter = false
    private var showImporter: Bool {
        get { showAnyImporter && importerKind == .file }
        nonmutating set {
            if newValue { importerKind = .file; showAnyImporter = true }
            else if importerKind == .file { showAnyImporter = false }
        }
    }
    private var showImageImporter: Bool {
        get { showAnyImporter && importerKind == .image }
        nonmutating set {
            if newValue { importerKind = .image; showAnyImporter = true }
            else if importerKind == .image { showAnyImporter = false }
        }
    }
    @State private var replacementDDS: Data?
    @State private var replacementName = ""
    @State private var replacementPreview: UIImage?
    @State private var replacementTextureID: Int?
    @State private var rebuiltYTD: Data?
    @State private var optimizerScale = 0.5
    @State private var optimizationResult: YTDOptimizationResult?
    @State private var errorMessage: String?
    @State private var isImporting = false
    @State private var importedWorkspaceURL: URL?
    @State private var importedWorkspaceIsRPF = false
    @State private var inspectedFileURL: URL?
    @State private var showFileInspector = false
    @State private var showImportedWorkspace = false
    @State private var showModProjects = false
    @State private var showAppearanceSettings = false
    @State private var showCharacterPack = false
    @State private var showOptimizer = false

    /// Opens the real iOS Files browser through UIKit (see ModDocumentPicker) for single-file open.
    private func presentFilePicker() {
        ModDocumentPicker.present(multiple: false) { urls in
            if let url = urls.first { stageAndRoute(url) }
        }
    }

    /// Copies the picked/opened document into app-owned storage first (off the main thread, with the
    /// progress overlay), then routes the app-owned copy. Failures always surface in the alert.
    private func stageAndRoute(_ source: URL) {
        guard !isImporting else { return }
        isImporting = true
        Task {
            do {
                let staged = try await Task.detached(priority: .userInitiated) { try ImportStager.stage(source) }.value
                isImporting = false
                routeImportedFile(staged)
            } catch {
                isImporting = false
                errorMessage = error.localizedDescription
            }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                appearance.backgroundColor.ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: appearance.itemSpacing) {
                        header
                        if let doc = document { inspector(doc) } else { emptyState }
                        features
                        NavigationLink("Fit one .ytd or .rpf to memory") { SingleFileFitView() }
                        Image("StudioLogo").resizable().scaledToFit().frame(height: 56).frame(maxWidth: .infinity)
                        Text("YTD Studio • Experimental iOS build")
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(.white.opacity(0.28))
                            .frame(maxWidth: .infinity).padding(.top, 6)
                    }.padding(appearance.itemSpacing)
                }
                if isImporting {
                    VStack(spacing: 10) {
                        ProgressView().tint(.cyan)
                        Text("Reading and validating file…")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    .padding(18)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
                }
            }
            .toolbar(.hidden, for: .navigationBar)
            .fileImporter(isPresented: $showAnyImporter,
                          allowedContentTypes: importerKind == .file ? [.item] : [.image],
                          allowsMultipleSelection: false) { result in
                switch importerKind {
                case .file: openFile(result)
                case .image: prepareReplacement(result)
                }
            }
            // Lets Files, AirDrop and compatible file providers hand a .ytd directly to YTD Studio.
            .onOpenURL { url in
                openExternalFile(url)
            }
            .sheet(isPresented: $showImportedWorkspace, onDismiss: { importedWorkspaceURL = nil; importedWorkspaceIsRPF = false }) {
                if let url = importedWorkspaceURL {
                    ImportedFileWorkspaceView(sourceURL: url, forceRPF: importedWorkspaceIsRPF) { extractedURL in
                        showImportedWorkspace = false
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                            routeImportedFile(extractedURL)
                        }
                    }
                }
            }
            .sheet(isPresented: $showFileInspector, onDismiss: { inspectedFileURL = nil }) {
                if let inspectedFileURL {
                    GenericAssetInspectorView(fileURL: inspectedFileURL)
                }
            }
            .sheet(isPresented: $showModProjects) { ModProjectWorkspaceView() }
            .fullScreenCover(isPresented: $showOptimizer) { ModOptimizerView() }
            .sheet(isPresented: $showAppearanceSettings) { AppearanceSettingsView().environmentObject(appearance) }
            .sheet(isPresented: $showCharacterPack) {
                CharacterSamplePackView { url in routeImportedFile(url) }
            }
            .alert("YTD could not be opened", isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "Unknown error") }
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("RAGE ASSET WORKBENCH").font(.system(size: 10, weight: .black)).tracking(2.5).foregroundStyle(appearance.accentColor)
                Image("StudioLogo").resizable().scaledToFit().frame(maxHeight: 110).accessibilityLabel("GTA V Optimizer")
                Text("GTA V texture dictionary inspector").font(.system(size: 12)).foregroundStyle(.white.opacity(0.5))
            }
            Spacer()
            Button { showAppearanceSettings = true } label: {
                Image(systemName: "slider.horizontal.3").font(.system(size: 20, weight: .bold)).foregroundStyle(appearance.accentColor)
                    .frame(width: 48, height: 48).background(appearance.surfaceColor, in: RoundedRectangle(cornerRadius: appearance.cardRadius))
            }.accessibilityLabel("Customize interface")
            Image(systemName: "square.stack.3d.up.fill").font(.system(size: 26)).foregroundStyle(appearance.accentColor)
                .frame(width: 54, height: 54).background(appearance.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: appearance.cardRadius))
        }.padding(.top, 10)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "doc.viewfinder").font(.system(size: 43)).foregroundStyle(appearance.accentColor)
            Text("Open a GTA V asset or mod archive").font(.system(size: 21 * appearance.fontMultiplier, weight: .bold)).foregroundStyle(appearance.textColor)
            Button { showOptimizer = true } label: {
                Label("Import Mods to Optimize", systemImage: "bolt.horizontal.circle.fill").font(.system(size: 17, weight: .heavy))
                    .frame(maxWidth: .infinity).padding(.vertical, 18)
                    .background(appearance.accentColor, in: RoundedRectangle(cornerRadius: appearance.cardRadius)).foregroundStyle(.black)
            }
            Text("Import YTD textures, or open ZIP, 7Z, RAR, OIV, TAR and CAB mod archives. Unencrypted RPF7 files support directory browsing and selected-entry opening; new OPEN archives can be built from Mod Projects.")
                .font(.system(size: 13 * appearance.fontMultiplier)).foregroundStyle(appearance.textColor.opacity(0.65)).multilineTextAlignment(.center)
            Button { presentFilePicker() } label: {
                Label("Open single file or archive", systemImage: "folder").font(.system(size: 15, weight: .bold))
                    .frame(maxWidth: .infinity).padding(.vertical, 15)
                    .background(appearance.accentColor, in: RoundedRectangle(cornerRadius: appearance.cardRadius)).foregroundStyle(.black)
            }.padding(.top, 4)
        }.padding(22).frame(maxWidth: .infinity).background(appearance.surfaceColor, in: RoundedRectangle(cornerRadius: appearance.cardRadius))
    }

    private func inspector(_ doc: YTDDocument) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("OPEN RESOURCE").font(.system(size: 10, weight: .heavy)).tracking(2).foregroundStyle(.white.opacity(0.4))
                Spacer()
                Button("Open another") { presentFilePicker() }.font(.system(size: 12, weight: .semibold)).foregroundStyle(.cyan)
            }
            VStack(alignment: .leading, spacing: 7) {
                Text(doc.sourceURL.lastPathComponent).font(.system(size: 15, weight: .bold)).lineLimit(1)
                HStack(spacing: 8) {
                    tag("RSC7"); tag("VERSION \(doc.version)")
                    tag("\(doc.textures.count) TEXTURE\(doc.textures.count == 1 ? "" : "S")")
                }
            }.padding(14).background(.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 14))

            VStack(alignment: .leading, spacing: 11) {
                HStack {
                    Text("TEXTURE PACK OPTIMIZER")
                        .font(.system(size: 10, weight: .heavy)).tracking(2).foregroundStyle(.cyan)
                    Spacer()
                    tag("BETA")
                }
                Text("Downscale every supported texture in this YTD to reduce its in-game texture memory footprint.")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.58))
                HStack {
                    Text("Resolution scale")
                    Spacer()
                    Text("\(Int(optimizerScale * 100))%")
                        .font(.system(size: 13, weight: .bold, design: .rounded)).foregroundStyle(.cyan)
                }
                Slider(value: $optimizerScale, in: 0.25...0.90, step: 0.05).tint(.cyan)
                HStack {
                    Text("25% • smallest")
                    Spacer()
                    Text("90% • highest detail")
                }.font(.system(size: 9, weight: .medium)).foregroundStyle(.white.opacity(0.4))
                Button {
                    do { optimizationResult = try doc.optimizeTextures(scale: optimizerScale) }
                    catch { errorMessage = error.localizedDescription }
                } label: {
                    Label("Optimize all supported textures", systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 13, weight: .bold))
                        .frame(maxWidth: .infinity).padding(.vertical, 13)
                        .background(.cyan, in: RoundedRectangle(cornerRadius: 11)).foregroundStyle(.black)
                }
                if let result = optimizationResult {
                    Divider().overlay(.white.opacity(0.12))
                    Text("OPTIMIZATION REPORT")
                        .font(.system(size: 9, weight: .heavy)).tracking(1.5).foregroundStyle(.green)
                    HStack {
                        metric("Textures optimized", "\(result.optimizedTextures)")
                        metric("Skipped / unsupported", "\(result.skippedTextures)")
                    }
                    HStack {
                        metric("Texture payload before", ByteCountFormatter.string(fromByteCount: Int64(result.originalTextureBytes), countStyle: .file))
                        metric("After", ByteCountFormatter.string(fromByteCount: Int64(result.optimizedTextureBytes), countStyle: .file))
                    }
                    Text("Estimated texture payload reduction: \(Int(result.savingsPercent.rounded()))%")
                        .font(.system(size: 12, weight: .bold)).foregroundStyle(.green)
                    Text("YTD file size: \(ByteCountFormatter.string(fromByteCount: Int64(result.originalFileBytes), countStyle: .file)) → \(ByteCountFormatter.string(fromByteCount: Int64(result.optimizedFileBytes), countStyle: .file)). File-size savings can differ from texture-memory savings because the RSC7 resource allocation is preserved.")
                        .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                    SaveToFilesButton(title: "Save optimized YTD to Files",
                                      filename: doc.sourceURL.deletingPathExtension().lastPathComponent + "_optimized.ytd",
                                      source: .data(result.data))
                    ShareLink(item: YTDShare(data: result.data,
                                             filename: doc.sourceURL.deletingPathExtension().lastPathComponent + "_optimized.ytd"),
                              preview: SharePreview("Optimized YTD")) {
                        Label("Export optimized YTD", systemImage: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .bold))
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .background(.green, in: RoundedRectangle(cornerRadius: 11)).foregroundStyle(.black)
                    }
                }
                Text("Current support: DXT1 / BC1 textures with readable previews. Other formats are left untouched. Alpha is not preserved by this BC1 path.")
                    .font(.system(size: 9)).foregroundStyle(.white.opacity(0.42))
            }
            .padding(14)
            .background(.cyan.opacity(0.055), in: RoundedRectangle(cornerRadius: 15))
            .overlay(RoundedRectangle(cornerRadius: 15).stroke(.cyan.opacity(0.18), lineWidth: 1))

            Text("TEXTURES").font(.system(size: 10, weight: .heavy)).tracking(2).foregroundStyle(.white.opacity(0.4))
            ExportAllDDSButton(textures: doc.textures).id(doc.sourceURL)
            ForEach(doc.textures) { texture in
                Button {
                    selectedTexture = texture.id
                    replacementDDS = nil
                    replacementPreview = nil
                    replacementTextureID = nil
                    replacementName = ""
                    rebuiltYTD = nil
                } label: {
                    HStack(spacing: 12) {
                        if let image = texture.preview {
                            Image(uiImage: image).resizable().interpolation(.none).scaledToFill()
                                .frame(width: 70, height: 54).clipShape(RoundedRectangle(cornerRadius: 8))
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text(texture.name).font(.system(size: 13, weight: .bold)).lineLimit(1)
                            Text("\(texture.width) × \(texture.height) • \(texture.formatName) • \(texture.mipLevels) mips")
                                .font(.system(size: 10)).foregroundStyle(.white.opacity(0.5))
                        }
                        Spacer()
                        Image(systemName: selectedTexture == texture.id ? "checkmark.circle.fill" : "chevron.right").foregroundStyle(.cyan)
                    }.padding(10).background(selectedTexture == texture.id ? .cyan.opacity(0.1) : .white.opacity(0.045), in: RoundedRectangle(cornerRadius: 13))
                }.buttonStyle(.plain)
            }

            if let texture = doc.textures.first(where: { $0.id == selectedTexture }) {
                VStack(alignment: .leading, spacing: 12) {
                    Text("TEXTURE PREVIEW").font(.system(size: 10, weight: .heavy)).tracking(2).foregroundStyle(.white.opacity(0.4))
                    if let image = texture.preview {
                        Image(uiImage: image).resizable().interpolation(.none).scaledToFit()
                            .frame(maxWidth: .infinity).background(Color.black, in: RoundedRectangle(cornerRadius: 12))
                            .clipShape(RoundedRectangle(cornerRadius: 12))
                    }
                    detailRow("Name", texture.name)
                    detailRow("Dimensions", "\(texture.width) × \(texture.height) × \(texture.depth)")
                    detailRow("Format", texture.formatName)
                    detailRow("Mip levels", "\(texture.mipLevels)")
                    detailRow("Stride field", "\(texture.stride)")
                    detailRow("Texture bytes", ByteCountFormatter.string(fromByteCount: Int64(texture.data.count), countStyle: .file))
                    if let png = texture.preview?.pngData() {
                        ShareLink(item: ImageShare(data: png), preview: SharePreview("\(texture.name).png")) {
                            Label("Export PNG preview", systemImage: "square.and.arrow.up")
                                .font(.system(size: 14, weight: .bold)).frame(maxWidth: .infinity).padding(.vertical, 13)
                                .background(.cyan, in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(.black)
                        }
                    }

                    Divider().overlay(.white.opacity(0.12))
                    Text("REPLACEMENT WORKSPACE").font(.system(size: 10, weight: .heavy)).tracking(2).foregroundStyle(.cyan)
                    Text("Import an image, preview the resized result, export a DDS, or build a separate edited YTD. The rebuild preserves the resource layout and patches a same-size DXT1 mip chain.")
                        .font(.system(size: 11)).foregroundStyle(.white.opacity(0.55))
                    Button {
                        replacementDDS = nil
                        replacementPreview = nil
                        rebuiltYTD = nil
                        showImageImporter = true
                    } label: {
                        Label("Import replacement image", systemImage: "photo.badge.plus")
                            .font(.system(size: 13, weight: .bold)).frame(maxWidth: .infinity).padding(.vertical, 12)
                            .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 11)).foregroundStyle(.white)
                    }
                    if let preview = replacementPreview, let dds = replacementDDS,
                       replacementTextureID == texture.id {
                        Image(uiImage: preview).resizable().interpolation(.none).scaledToFit()
                            .frame(maxWidth: .infinity).frame(maxHeight: 180)
                            .background(.black, in: RoundedRectangle(cornerRadius: 10))
                        Text("Prepared \(replacementName) • \(dds.count.formatted()) bytes")
                            .font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundStyle(.green)
                        ShareLink(item: DDSShare(data: dds), preview: SharePreview(replacementName)) {
                            Label("Export DXT1 replacement (.dds)", systemImage: "square.and.arrow.up")
                                .font(.system(size: 13, weight: .bold)).frame(maxWidth: .infinity).padding(.vertical, 13)
                                .background(.cyan, in: RoundedRectangle(cornerRadius: 12)).foregroundStyle(.black)
                        }
                        if texture.format == 0x31545844, let doc = document {
                            Button {
                                do { rebuiltYTD = try doc.rebuildReplacing(textureID: texture.id, with: preview) }
                                catch { errorMessage = error.localizedDescription }
                            } label: {
                                Label("Build replacement YTD", systemImage: "hammer")
                                    .font(.system(size: 13, weight: .bold)).frame(maxWidth: .infinity).padding(.vertical, 12)
                                    .background(.green.opacity(0.18), in: RoundedRectangle(cornerRadius: 11)).foregroundStyle(.green)
                            }
                            if let rebuilt = rebuiltYTD {
                                Text("Rebuilt resource verified • \(rebuilt.count.formatted()) bytes")
                                    .font(.system(size: 10, weight: .medium, design: .monospaced)).foregroundStyle(.green)
                                SaveToFilesButton(title: "Save rebuilt YTD to Files",
                                                  filename: doc.sourceURL.deletingPathExtension().lastPathComponent + "_edited.ytd",
                                                  source: .data(rebuilt))
                                ShareLink(item: YTDShare(data: rebuilt,
                                                        filename: doc.sourceURL.deletingPathExtension().lastPathComponent + "_edited.ytd"),
                                          preview: SharePreview("Edited YTD resource")) {
                                    Label("Export rebuilt .ytd", systemImage: "square.and.arrow.up")
                                        .font(.system(size: 13, weight: .bold)).frame(maxWidth: .infinity).padding(.vertical, 12)
                                        .background(.green, in: RoundedRectangle(cornerRadius: 11)).foregroundStyle(.black)
                                }
                            }
                        } else {
                            Text("YTD rebuilding is currently enabled for DXT1/BC1 textures. Other formats are read-only in this build.")
                                .font(.system(size: 10)).foregroundStyle(.white.opacity(0.45))
                        }
                    }
                }.padding(14).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 16))
            }

            VStack(alignment: .leading, spacing: 7) {
                Text("RESOURCE VALIDATION").font(.system(size: 10, weight: .heavy)).tracking(2).foregroundStyle(.white.opacity(0.4))
                detailRow("Decompressed", "\(doc.decompressedSize.formatted()) bytes")
                detailRow("System flags", String(format: "0x%08X", doc.systemFlags))
                detailRow("Graphics flags", String(format: "0x%08X", doc.graphicsFlags))
                Text("SHA-256  \(doc.sha256)").font(.system(size: 9, design: .monospaced)).foregroundStyle(.cyan).textSelection(.enabled)
            }.padding(14).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private var features: some View {
        VStack(alignment: .leading, spacing: appearance.itemSpacing) {
            HStack {
                Text("ASSET WORKSPACES").font(.system(size: 10, weight: .heavy)).tracking(2).foregroundStyle(.white.opacity(0.4))
                Spacer()
                Button { showCharacterPack = true } label: { Label("Character files", systemImage: "person.crop.square") .font(.system(size: 11, weight: .bold)) }.foregroundStyle(appearance.accentColor)
                Button { showModProjects = true } label: { Label("Mod Projects", systemImage: "folder.badge.plus").font(.system(size: 11, weight: .bold)) }.foregroundStyle(appearance.accentColor)
            }
            feature("3D Model Workshop", "SceneKit / Model I/O • OBJ, DAE, SCN, USDZ, STL, PLY import • transform and OBJ export", "cube.transparent")
            feature("Metadata editor", "UTF-8 XML / META / INI / JSON / DAT text editing • syntax validation • atomic save + backup", "chevron.left.forwardslash.chevron.right")
            feature("DDS texture preview", "BC1 / DXT1, BC2 / DXT3, BC3 / DXT5 and 32-bit RGB(A) decoding", "photo")
            Text("WORKBENCH CAPABILITIES").font(.system(size: 10, weight: .heavy)).tracking(2).foregroundStyle(appearance.textColor.opacity(0.5))
            feature("Texture replacement", "Working • same-size DXT1 rebuild + round-trip check", "arrow.triangle.2.circlepath")
            feature("DDS decoding and preview", "BC1 / BC2 / BC3 / BC4 / BC5 and 32-bit DDS preview; native YTD encode remains limited to the existing BC1 workflow", "square.and.arrow.down")
            feature("Mod archive workspace", "ZIP / 7Z / RAR / TAR / CAB extraction • ZIP repack", "archivebox")
            feature("OIV package tools", "Inspect / extract • repack gated by assembly.xml", "shippingbox")
            feature("RPF7 archive support", "NONE / OPEN TOC browsing • selected-entry extraction • build new OPEN archives from Mod Projects", "archivebox")
            feature("Reversible mod projects", "Working copies, protected originals, SHA-256 checksums, restore, and asset export", "clock.arrow.circlepath")
        }
    }

    private func tag(_ value: String) -> some View {
        Text(value).font(.system(size: 9 * appearance.fontMultiplier, weight: .heavy)).padding(.horizontal, 8).padding(.vertical, 5)
            .background(appearance.accentColor.opacity(0.13), in: Capsule()).foregroundStyle(appearance.accentColor)
    }
    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.system(size: 9)).foregroundStyle(.white.opacity(0.42))
            Text(value).font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(.white)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detailRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(key).font(.system(size: 11)).foregroundStyle(.white.opacity(0.48))
            Spacer()
            Text(value).font(.system(size: 11, weight: .semibold, design: .monospaced)).multilineTextAlignment(.trailing).textSelection(.enabled)
        }
    }
    private func feature(_ title: String, _ subtitle: String, _ icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).foregroundStyle(appearance.accentColor).frame(width: 26)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12 * appearance.fontMultiplier, weight: .bold)).foregroundStyle(appearance.textColor)
                Text(subtitle).font(.system(size: 10 * appearance.fontMultiplier)).foregroundStyle(appearance.textColor.opacity(0.62))
            }
            Spacer()
        }.padding(12).background(appearance.layoutStyle == "Flat" ? Color.clear : appearance.surfaceColor.opacity(appearance.layoutStyle == "Glass" ? 0.62 : 1), in: RoundedRectangle(cornerRadius: appearance.cardRadius))
    }

    private func openFile(_ result: Result<[URL], Error>) {
        do {
            guard let source = try result.get().first else { return } // User cancelled.
            stageAndRoute(source)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openExternalFile(_ source: URL) {
        stageAndRoute(source)
    }

    /// Route every incoming document by extension first, then let the relevant parser validate its bytes.
    private func routeImportedFile(_ source: URL) {
        guard source.isFileURL else {
            errorMessage = "YTD Studio can only import local document URLs. Save the shared item to Files first, then open it again."
            return
        }
        let ext = source.pathExtension.lowercased()
        if ext == "ytd" {
            loadYTD(from: source)
            return
        }
        let archiveExtensions: Set<String> = ["zip", "rar", "7z", "oiv", "tar", "tgz", "cab", "lha", "lzh", "ar", "cpio", "iso", "warc", "mtree"]
        let isTarGzip = source.lastPathComponent.lowercased().hasSuffix(".tar.gz")
        if archiveExtensions.contains(ext) || isTarGzip || ext == "rpf" {
            importedWorkspaceURL = source
            importedWorkspaceIsRPF = ext == "rpf"
            showImportedWorkspace = true
            return
        }
        let inspectableExtensions: Set<String> = ["dds", "png", "jpg", "jpeg", "tga", "bmp", "tif", "tiff", "xml", "meta", "ini", "dat", "txt", "json", "cfg", "ymt", "ymap", "ytyp", "ydr", "ydd", "yft", "ybn", "ycd", "fxc", "rel", "wav", "awc"]
        if inspectableExtensions.contains(ext) {
            inspectFile(from: source)
            return
        }
        // Unknown extensions are not rejected by the picker. Probe a short header so renamed
        // RSC7 YTD, RPF7, ZIP, 7z, RAR, CAB, and TAR archives can still be routed by signature.
        Task {
            do {
                let header = try readCoordinatedHeader(source, count: 262)
                if header.starts(with: Data("RSC7".utf8)) {
                    loadYTD(from: source)
                } else if header.starts(with: Data("RPF7".utf8)) {
                    importedWorkspaceURL = source
                    importedWorkspaceIsRPF = true
                    showImportedWorkspace = true
                } else if Self.isRecognizedArchiveHeader(header) {
                    importedWorkspaceURL = source
                    importedWorkspaceIsRPF = false
                    showImportedWorkspace = true
                } else {
                    inspectFile(from: source)
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func inspectFile(from source: URL) {
        guard !isImporting else { return }
        isImporting = true
        Task {
            do {
                let staged = try await Task.detached(priority: .userInitiated) { () throws -> URL in
                    let data = try readCoordinatedFile(source, maximumBytes: 128 * 1024 * 1024)
                    let destination = FileManager.default.temporaryDirectory
                        .appendingPathComponent("YTDStudio-Inspect-\(UUID().uuidString)-\(source.lastPathComponent)")
                    try data.write(to: destination, options: .atomic)
                    return destination
                }.value
                inspectedFileURL = staged
                showFileInspector = true
            } catch {
                errorMessage = error.localizedDescription
            }
            isImporting = false
        }
    }

    private static func isRecognizedArchiveHeader(_ data: Data) -> Bool {
        if data.starts(with: [0x50, 0x4B]) { return true } // ZIP / OIV
        if data.starts(with: [0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C]) { return true } // 7z
        if data.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1A, 0x07]) { return true } // RAR
        if data.starts(with: [0x4D, 0x53, 0x43, 0x46]) { return true } // CAB
        if data.count >= 262 && data.subdata(in: 257..<262) == Data("ustar".utf8) { return true } // TAR
        return false
    }

    private func readCoordinatedHeader(_ source: URL, count: Int) throws -> Data {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var readResult: Result<Data, Error>?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordinationError) { coordinated in
            readResult = Result {
                let values = try coordinated.resourceValues(forKeys: [.isRegularFileKey])
                guard values.isRegularFile == true else { throw YTDError("Select a regular file, not a folder.") }
                let handle = try FileHandle(forReadingFrom: coordinated)
                defer { try? handle.close() }
                return try handle.read(upToCount: count) ?? Data()
            }
        }
        if let coordinationError { throw coordinationError }
        guard let readResult else { throw YTDError("The file provider did not return readable file data.") }
        return try readResult.get()
    }

    private func loadYTD(from source: URL) {
        guard !isImporting else { return }
        isImporting = true
        Task {
            do {
                let parsed = try await Task.detached(priority: .userInitiated) {
                    let data = try readCoordinatedFile(source, maximumBytes: 256 * 1024 * 1024)
                    return try YTDDocument.open(url: source, data: data)
                }.value
                document = parsed
                selectedTexture = 0
                replacementDDS = nil
                replacementPreview = nil
                replacementName = ""
                replacementTextureID = nil
                rebuiltYTD = nil
                optimizationResult = nil
            } catch {
                errorMessage = error.localizedDescription
            }
            isImporting = false
        }
    }

    private func prepareReplacement(_ result: Result<[URL], Error>) {
        do {
            guard let source = try result.get().first,
                  let texture = document?.textures.first(where: { $0.id == selectedTexture }) else { return }
            let raw = try readCoordinatedFile(source, maximumBytes: 128 * 1024 * 1024)
            guard let image = UIImage(data: raw) else {
                throw YTDError("The selected image could not be decoded. Choose a valid supported image.")
            }
            guard let resized = image.resizedForTexture(width: texture.width, height: texture.height),
                  let rgba = resized.rgbaPixels() else {
                throw YTDError("Could not resize or read pixels from the replacement image.")
            }
            let compressed = try DXT1Encoder.encode(rgba: rgba, width: texture.width, height: texture.height)
            let dds = DXT1Encoder.makeDDS(width: texture.width, height: texture.height, blocks: compressed)
            replacementDDS = dds
            replacementPreview = resized
            replacementTextureID = texture.id
            replacementName = "\(texture.name)_replacement.dds"
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct YTDShare: Transferable {
    let data: Data
    let filename: String
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: UTType(filenameExtension: "ytd") ?? .data) { item in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent(item.filename)
            try item.data.write(to: url, options: .atomic)
            return SentTransferredFile(url)
        }
    }
}

struct DDSShare: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .data) { $0.data }
    }
}

extension UIImage {
    func resizedForTexture(width: Int, height: Int) -> UIImage? {
        guard width > 0, height > 0, width <= 8192, height <= 8192 else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.black.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            self.draw(in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    func rgbaPixels() -> [UInt8]? {
        guard let cg = self.cgImage else { return nil }
        let width = cg.width, height = cg.height
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        let rendered = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return rendered ? bytes : nil
    }
}

enum DXT1Encoder {
    static func encode(rgba: [UInt8], width: Int, height: Int) throws -> Data {
        guard width > 0, height > 0, width <= 8192, height <= 8192,
              rgba.count == width * height * 4 else {
            throw YTDError("Invalid image dimensions or pixel buffer.")
        }
        let bxCount = (width + 3) / 4
        let byCount = (height + 3) / 4
        var output = Data()
        output.reserveCapacity(bxCount * byCount * 8)

        func pack565(_ r: Int, _ g: Int, _ b: Int) -> UInt16 {
            UInt16(((r * 31 + 127) / 255) << 11 |
                   ((g * 63 + 127) / 255) << 5 |
                   ((b * 31 + 127) / 255))
        }
        func unpack565(_ v: UInt16) -> (Int, Int, Int) {
            (Int((v >> 11) & 31) * 255 / 31,
             Int((v >> 5) & 63) * 255 / 63,
             Int(v & 31) * 255 / 31)
        }

        for by in 0..<byCount {
            for bx in 0..<bxCount {
                var pixels: [(Int, Int, Int)] = []
                pixels.reserveCapacity(16)
                for py in 0..<4 {
                    for px in 0..<4 {
                        let x = min(width - 1, bx * 4 + px)
                        let y = min(height - 1, by * 4 + py)
                        let p = (y * width + x) * 4
                        pixels.append((Int(rgba[p]), Int(rgba[p+1]), Int(rgba[p+2])))
                    }
                }

                // A simple bounding-box endpoint fit. This is a valid baseline BC1 encoder,
                // prioritizing correctness and portability over high-end compression quality.
                let minR = pixels.map{$0.0}.min() ?? 0, maxR = pixels.map{$0.0}.max() ?? 0
                let minG = pixels.map{$0.1}.min() ?? 0, maxG = pixels.map{$0.1}.max() ?? 0
                let minB = pixels.map{$0.2}.min() ?? 0, maxB = pixels.map{$0.2}.max() ?? 0
                var c0 = pack565(maxR, maxG, maxB)
                var c1 = pack565(minR, minG, minB)
                if c0 <= c1 {
                    if c1 < UInt16.max { c0 = c1 + 1 } else { c1 = c0 > 0 ? c0 - 1 : 0 }
                }
                let a = unpack565(c0), b = unpack565(c1)
                let palette = [
                    a, b,
                    ((2*a.0+b.0)/3, (2*a.1+b.1)/3, (2*a.2+b.2)/3),
                    ((a.0+2*b.0)/3, (a.1+2*b.1)/3, (a.2+2*b.2)/3)
                ]
                var indices: UInt32 = 0
                for i in 0..<16 {
                    let px = pixels[i]
                    var best = Int.max, bestIndex = 0
                    for j in 0..<4 {
                        let q = palette[j]
                        let dr = px.0-q.0, dg = px.1-q.1, db = px.2-q.2
                        let error = dr*dr + dg*dg + db*db
                        if error < best { best = error; bestIndex = j }
                    }
                    indices |= UInt32(bestIndex) << UInt32(i * 2)
                }
                output.appendLE(c0)
                output.appendLE(c1)
                output.appendLE(indices)
            }
        }
        return output
    }

    static func makeDDS(width: Int, height: Int, blocks: Data) -> Data {
        var dds = Data("DDS ".utf8)
        dds.appendLE(UInt32(124))                 // DDS_HEADER size
        dds.appendLE(UInt32(0x00081007))          // CAPS | HEIGHT | WIDTH | PIXELFORMAT | LINEARSIZE
        dds.appendLE(UInt32(height))
        dds.appendLE(UInt32(width))
        dds.appendLE(UInt32(blocks.count))        // linear size, including the single base mip
        dds.appendLE(UInt32(0))                   // depth
        dds.appendLE(UInt32(1))                   // mip count
        for _ in 0..<11 { dds.appendLE(UInt32(0)) }
        dds.appendLE(UInt32(32))                  // DDS_PIXELFORMAT size
        dds.appendLE(UInt32(0x4))                 // DDPF_FOURCC
        dds.append(contentsOf: Array("DXT1".utf8))
        dds.appendLE(UInt32(0)); dds.appendLE(UInt32(0)); dds.appendLE(UInt32(0)); dds.appendLE(UInt32(0))
        dds.appendLE(UInt32(0))                   // alpha bit mask
        dds.appendLE(UInt32(0x1000))              // DDSCAPS_TEXTURE
        dds.appendLE(UInt32(0)); dds.appendLE(UInt32(0)); dds.appendLE(UInt32(0)); dds.appendLE(UInt32(0))
        dds.append(blocks)
        return dds
    }
}

extension Data {
    mutating func appendLE<T: FixedWidthInteger>(_ value: T) {
        var little = value.littleEndian
        Swift.withUnsafeBytes(of: &little) { append(contentsOf: $0) }
    }
}

struct ImageShare: Transferable {
    let data: Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.data }
    }
}

struct ExportAllDDSButton: View {
    let textures: [YTDTexture]
    @State private var urls: [URL] = []
    @State private var message = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button("Export all textures as DDS") { prepare() }
            if !urls.isEmpty { ShareLink("Share or save \(urls.count) DDS file(s)", items: urls) }
            if !message.isEmpty { Text(message).font(.caption) }
        }
    }

    private func prepare() {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("dds-" + UUID().uuidString)
        var written: [URL] = [], skipped: [String] = []
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            for t in textures {
                guard t.depth <= 1, let layout = TextureReduction.layout(for: t.format),
                      TextureReduction.levelSizes(width: t.width, height: t.height, mips: t.mipLevels, bytesPerBlock: layout.bytesPerBlock, blockCompressed: layout.blockCompressed).reduce(0, +) == t.data.count,
                      let dds = DDSExporter.file(format: t.format, width: t.width, height: t.height, mips: t.mipLevels, data: t.data)
                else { skipped.append(t.name); continue }
                let url = folder.appendingPathComponent("\(t.id)_" + ModDocumentExporter.sanitizedFilename(t.name) + ".dds")
                try dds.write(to: url)
                written.append(url)
            }
            message = skipped.isEmpty ? "" : "Not exported: " + skipped.joined(separator: ", ")
        } catch { message = error.localizedDescription }
        urls = written
    }
}
