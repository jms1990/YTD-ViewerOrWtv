import Foundation

// MARK: - Texture reduction by dropping top mip levels
//
// Why this method: a YTD stores each texture as a full mip chain of already-encoded blocks
// (BC1/BC3/BC4/BC5/BC7/uncompressed). Mip level N+1 is a pre-filtered half-size version of level N.
// Removing the largest level(s) therefore halves the resolution WITHOUT decoding or re-encoding
// any pixel data, so it works for every format whose layout is known, adds no new compression
// artifacts, and cannot produce a malformed block. Only the metadata (width, height, stride,
// mip count) is rewritten, and the texture's pixel data is moved to the front of its original
// allocation. The freed tail is zero-filled; for plain texture dictionaries the segment is then repacked.
//
// The declared (streaming) size: the RSC7 page flags describe the allocation the game makes, so after
// the pixel data shrinks, the graphics segment is re-laid-out into smaller pages and new flags are
// written (RSC7PageLayout below). Embedded dictionaries (YDR/YFT) share their graphics segment with
// vertex/index buffers, so for those the declared size is left unchanged and the report says so.

struct TextureReductionPolicy: Equatable {
    /// Longest edge allowed after reduction.
    var maxEdge: Int
    /// Never reduce a texture so that its shortest edge goes below this.
    var minEdge: Int = 64
    var caps: [Int: Int] = [:]
    var resample = false
    /// Texture ids the user deselected; always preserved unchanged.
    var skip: Set<Int> = []
    /// Keep textures that look like normal maps (BC5 or *_n names) at full size.
    var preserveNormalMaps = false
    /// Keep textures that look like specular maps (*_s names) at full size.
    var preserveSpecularMaps = false
    /// Separate, usually smaller, limit for decal textures (names containing "decal"); nil = maxEdge.
    var decalMaxEdge: Int? = nil
    /// Convert DXT5 textures whose alpha is fully opaque (every texel decodes to 255) to DXT1. The colour
    /// blocks are re-ordered, not re-encoded, so every texel decodes to the same RGBA value at half the size.
    var convertOpaqueDXT5 = false
    /// Relative scale applied to every texture on top of the size limits: 0 = original size, 1 = 50 %,
    /// 2 = 25 %, 3 = 12.5 % of each texture's own longest edge. Halving steps only, because GTA V mip chains
    /// halve per level: any other factor would need a full re-encode of every level.
    var scaleSteps = 0
    /// Continuous relative scale in percent of each texture's own longest edge (100 = off). Because mip levels
    /// halve, the result is the largest halving step that is not above this target (70 % of 2048 → 1024).
    var scalePercent: Double = 100
    /// Limits by texture role (nil = the general limit): normal maps (BC5 / *_n), specular maps (*_s),
    /// and everything else ("diffuse").
    var normalMaxEdge: Int? = nil
    var specularMaxEdge: Int? = nil
    var diffuseMaxEdge: Int? = nil
    /// Per-texture overrides by lowercased texture name: a longest-edge limit, or 0 = keep unchanged.
    /// They win over every other limit, including the graphics-memory budget.
    var nameCaps: [String: Int] = [:]
    /// Textures without a mip chain are resized by decoding, filtering (Lanczos-3, linear light, premultiplied
    /// alpha, normal maps renormalised) and re-encoding in the same format (TextureCodec). Off: the older
    /// block-by-block refit (BlockResampler), kept as the fallback.
    var filteredResample = true
    /// After resizing a texture that has no mip chain, generate a full chain (down to 4 px for block formats).
    /// The texture then takes 4/3 of its resized level, still far below the original; distant surfaces stop
    /// shimmering. Off by default because it adds memory compared with the single resized level.
    var rebuildMips = false
}

struct TextureReductionEntry: Identifiable {
    let id: Int
    let name: String
    let format: String
    let oldWidth: Int, oldHeight: Int
    let newWidth: Int, newHeight: Int
    let oldBytes: Int, newBytes: Int
    let reduced: Bool
    /// Why a texture was preserved; empty when reduced.
    let reason: String
    /// Re-encoding quality (lowest PSNR of its levels against the filtered reference) and mip change, when re-encoded.
    var quality: String = ""
}

struct TextureReductionResult {
    let data: Data
    let entries: [TextureReductionEntry]
    let originalFileBytes: Int
    let rebuiltFileBytes: Int
    /// RSC7 graphics page flags before/after: the memory the game allocates for this resource.
    var declaredGraphicsBefore: Int = 0
    var declaredGraphicsAfter: Int = 0
    var repackNote: String = ""
    var reducedCount: Int { entries.filter(\.reduced).count }
    var preservedCount: Int { entries.count - reducedCount }
    var textureBytesBefore: Int { entries.filter(\.reduced).reduce(0) { $0 + $1.oldBytes } }
    var textureBytesAfter: Int { entries.filter(\.reduced).reduce(0) { $0 + $1.newBytes } }
    var summary: String {
        let kept = Dictionary(grouping: entries.filter { !$0.reduced }, by: \.reason)
            .map { "\($0.value.count)× \($0.key)" }.sorted().joined(separator: ", ")
        return "\(reducedCount) texture(s) reduced (data \(textureBytesBefore)→\(textureBytesAfter) bytes)"
            + (preservedCount > 0 ? "; \(preservedCount) preserved" + (kept.isEmpty ? "" : " (\(kept))") : "")
            + (repackNote.isEmpty ? "" : "; " + repackNote)
    }
}

enum TextureReduction {
    struct Plan {
        let drop: Int
        let newWidth: Int, newHeight: Int, newStride: Int
        var newMips: Int
        let skipBytes: Int, oldBytes: Int
        var newBytes: Int
        var resample = false
        /// DXT5 -> DXT1 (opaque alpha verified); applied after any mip drop / resize.
        var convert = false
    }
    enum Decision { case reduce(Plan), keep(String) }
    /// Formats that can be halved without a full encoder: DXT1/DXT5 and BC4/BC5 are re-fitted block by
    /// block (BlockResampler); uncompressed 8/32-bit formats are box-filtered per byte channel.
    static let resampleFormats: Set<UInt32> = [0x31545844, 0x35545844, 0x31495441, 0x32495441, 21, 22, 32, 28, 50, 51]

    /// Halves one level of `format` (width × height). Returns nil for formats not in resampleFormats.
    static func halveLevel(_ data: Data, format: UInt32, width: Int, height: Int) -> Data? {
        switch format {
        case 0x31495441, 0x32495441: return BlockResampler.halveChannels(data, width: width, height: height, channels: format == 0x32495441 ? 2 : 1)
        case 0x31545844, 0x35545844: return BlockResampler.halve(data, width: width, height: height, bc3: format == 0x35545844)
        case 21, 22, 32: return BlockResampler.halveUncompressed(data, width: width, height: height, bytesPerPixel: 4)
        case 51: return BlockResampler.halveUncompressed(data, width: width, height: height, bytesPerPixel: 2)
        case 28, 50: return BlockResampler.halveUncompressed(data, width: width, height: height, bytesPerPixel: 1)
        default: return nil
        }
    }

    /// Storage layout for formats whose size calculation is known. nil = format not handled.
    static func layout(for format: UInt32) -> (bytesPerBlock: Int, blockCompressed: Bool)? { TextureFormatInfo.layout(format) }

    static func levelSizes(width: Int, height: Int, mips: Int, bytesPerBlock: Int, blockCompressed: Bool) -> [Int] {
        var sizes: [Int] = []
        var w = width, h = height
        for _ in 0..<mips {
            sizes.append(blockCompressed ? ((w + 3) / 4) * ((h + 3) / 4) * bytesPerBlock : w * h * bytesPerBlock)
            w = max(1, w / 2); h = max(1, h / 2)
        }
        return sizes
    }

    static let dxt1: UInt32 = 0x31545844, dxt5: UInt32 = 0x35545844

    /// True when every texel of a DXT5 block chain decodes to alpha 255 (checked per block from the
    /// alpha endpoints and all sixteen 3-bit indices, so the 0/255 special entries are handled).
    static func dxt5IsOpaque(_ data: Data) -> Bool {
        guard data.count % 16 == 0, !data.isEmpty else { return false }
        return data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            let b = raw.bindMemory(to: UInt8.self)
            var o = 0
            while o < b.count {
                let a0 = Int(b[o]), a1 = Int(b[o + 1])
                do {
                    var bits: UInt64 = 0
                    for i in 0..<6 { bits |= UInt64(b[o + 2 + i]) << UInt64(8 * i) }
                    for i in 0..<16 {
                        let idx = Int((bits >> UInt64(3 * i)) & 7)
                        let v: Int
                        switch idx {
                        case 0: v = a0
                        case 1: v = a1
                        default:
                            if a0 > a1 { v = ((8 - idx) * a0 + (idx - 1) * a1) / 7 }
                            else if idx == 6 { v = 0 } else if idx == 7 { v = 255 }
                            else { v = ((6 - idx) * a0 + (idx - 1) * a1) / 5 }
                        }
                        if v != 255 { return false }
                    }
                }
                o += 16
            }
            return true
        }
    }

    /// DXT5 -> DXT1 for opaque data: keeps each block's 8-byte colour part, forcing DXT1's 4-colour mode
    /// (c0 > c1) by swapping the endpoints and remapping indices (0<->1, 2<->3) when needed. In DXT5 the
    /// colour block always decodes in 4-colour mode, so the decoded RGB values are identical.
    static func dxt5ToDXT1(_ data: Data) -> Data {
        var out = [UInt8](repeating: 0, count: data.count / 2)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            var i = 0, o = 0
            while i + 16 <= b.count {
                let c0 = UInt16(b[i + 8]) | UInt16(b[i + 9]) << 8
                let c1 = UInt16(b[i + 10]) | UInt16(b[i + 11]) << 8
                var idx = UInt32(b[i + 12]) | UInt32(b[i + 13]) << 8 | UInt32(b[i + 14]) << 16 | UInt32(b[i + 15]) << 24
                var e0 = c0, e1 = c1
                if c0 < c1 { e0 = c1; e1 = c0; idx ^= 0x5555_5555 }
                else if c0 == c1 { idx = 0 }   // every palette entry equals c0; avoid 3-colour mode's transparent index
                out[o] = UInt8(e0 & 0xFF); out[o + 1] = UInt8(e0 >> 8); out[o + 2] = UInt8(e1 & 0xFF); out[o + 3] = UInt8(e1 >> 8)
                for k in 0..<4 { out[o + 4 + k] = UInt8((idx >> UInt32(8 * k)) & 0xFF) }
                i += 16; o += 8
            }
        }
        return Data(out)
    }

    static func decide(_ t: YTDTexture, policy: TextureReductionPolicy) -> Decision {
        let size = decideSize(t, policy: policy)
        guard policy.convertOpaqueDXT5, t.format == dxt5, !policy.skip.contains(t.id),
              !(policy.preserveNormalMaps && t.isLikelyNormalMap), !(policy.preserveSpecularMaps && t.isLikelySpecularMap),
              t.width > 0, t.height > 0, t.depth <= 1, t.stride % 2 == 0,
              TextureFormatInfo.chainBytes(format: dxt5, width: t.width, height: t.height, mips: t.mipLevels) == t.data.count,
              dxt5IsOpaque(t.data) else { return size }
        switch size {
        case .reduce(let p):
            return .reduce(Plan(drop: p.drop, newWidth: p.newWidth, newHeight: p.newHeight, newStride: p.newStride / 2, newMips: p.newMips,
                                skipBytes: p.skipBytes, oldBytes: p.oldBytes, newBytes: p.newBytes / 2, resample: p.resample, convert: true))
        case .keep:
            return .reduce(Plan(drop: 0, newWidth: t.width, newHeight: t.height, newStride: t.stride / 2, newMips: t.mipLevels,
                                skipBytes: 0, oldBytes: t.data.count, newBytes: t.data.count / 2, resample: false, convert: true))
        }
    }

    static func decideSize(_ t: YTDTexture, policy: TextureReductionPolicy) -> Decision {
        guard !policy.skip.contains(t.id) else { return .keep("not selected") }
        if policy.preserveNormalMaps && t.isLikelyNormalMap { return .keep("normal map preserved by setting") }
        if policy.preserveSpecularMaps && t.isLikelySpecularMap { return .keep("specular map preserved by setting") }
        var policy = policy
        let overridden = policy.nameCaps[t.name.lowercased()]
        if let o = overridden {
            if o <= 0 { return .keep("kept unchanged by your per-texture setting") }
            policy.caps[t.id] = o
            policy.maxEdge = max(policy.maxEdge, o)
        } else {
            if let decal = policy.decalMaxEdge, policy.caps[t.id] == nil, t.name.lowercased().contains("decal") { policy.caps[t.id] = decal }
            let roleEdge = t.isLikelyNormalMap ? policy.normalMaxEdge : (t.isLikelySpecularMap ? policy.specularMaxEdge : policy.diffuseMaxEdge)
            if let r = roleEdge { policy.caps[t.id] = min(policy.caps[t.id] ?? policy.maxEdge, r) }
        }
        guard let fmt = layout(for: t.format) else { return .keep("format not supported for reduction") }
        guard t.width > 0, t.height > 0 else { return .keep("damaged dimensions, preserved") }
        guard t.depth <= 1 else { return .keep("volume/cube texture") }
        let longest = max(t.width, t.height)
        var limit = min(policy.caps[t.id] ?? policy.maxEdge, policy.scaleSteps > 0 ? max(1, longest >> min(policy.scaleSteps, 8)) : Int.max)
        if overridden == nil, policy.scalePercent < 100 { limit = min(limit, max(1, Int(Double(longest) * max(1, policy.scalePercent) / 100))) }
        guard longest > limit else { return .keep("already within limit") }
        let single = t.mipLevels == 1
        if single {
            guard policy.resample else { return .keep("no mip chain (enable resizing of textures without mipmaps)") }
            guard TextureReduction.resampleFormats.contains(t.format) || (policy.filteredResample && TextureCodec.canCode(t.format)) else {
                return .keep("no mip chain and \(t.formatName) has no encoder in YTD Studio (BC7 and 10-bit formats are kept)")
            }
            guard !fmt.blockCompressed || (t.width % 4 == 0 && t.height % 4 == 0) else { return .keep("no mip chain and size is not a multiple of 4") }
        }

        let floorEdge = max(policy.minEdge, fmt.blockCompressed ? 4 : 1)
        var w = t.width, h = t.height, drop = 0
        while max(w, h) > limit, drop < (single ? 8 : t.mipLevels - 1) {
            let nw = max(1, w / 2), nh = max(1, h / 2)
            if min(nw, nh) < floorEdge || (single && fmt.blockCompressed && (nw % 4 != 0 || nh % 4 != 0)) || (single && (w % 2 != 0 || h % 2 != 0)) { break }
            w = nw; h = nh; drop += 1
        }
        guard drop > 0 else { return .keep("minimum edge \(policy.minEdge)px reached") }
        guard (t.stride * w) % t.width == 0 else { return .keep("stride not proportional to width") }

        let sizes = levelSizes(width: t.width, height: t.height, mips: t.mipLevels,
                               bytesPerBlock: fmt.bytesPerBlock, blockCompressed: fmt.blockCompressed)
        let total = sizes.reduce(0, +)
        guard total == t.data.count else { return .keep("mip layout does not match stored size") }
        if single {
            var mips = 1
            if policy.rebuildMips && policy.filteredResample && TextureCodec.canCode(t.format) {
                var mw = w, mh = h
                while mips < 13, min(mw / 2, mh / 2) >= (fmt.blockCompressed ? 4 : 1) { mw /= 2; mh /= 2; mips += 1 }
            }
            var new = levelSizes(width: w, height: h, mips: mips, bytesPerBlock: fmt.bytesPerBlock, blockCompressed: fmt.blockCompressed).reduce(0, +)
            if new > total { mips = 1; new = levelSizes(width: w, height: h, mips: 1, bytesPerBlock: fmt.bytesPerBlock, blockCompressed: fmt.blockCompressed)[0] }
            return .reduce(Plan(drop: drop, newWidth: w, newHeight: h, newStride: t.stride * w / t.width,
                                newMips: mips, skipBytes: 0, oldBytes: total, newBytes: new, resample: true))
        }
        let skip = sizes[..<drop].reduce(0, +)
        return .reduce(Plan(drop: drop, newWidth: w, newHeight: h, newStride: t.stride * w / t.width,
                            newMips: t.mipLevels - drop, skipBytes: skip, oldBytes: total, newBytes: total - skip))
    }
}

extension YTDDocument {
    /// Textures whose storage overlaps another texture's storage are never modified.
    private func sharedStorageIDs() -> Set<Int> {
        let sorted = textures.sorted { $0.graphicsDataOffset < $1.graphicsDataOffset }
        var shared = Set<Int>()
        for i in sorted.indices.dropFirst() {
            let prev = sorted[i - 1], cur = sorted[i]
            if cur.graphicsDataOffset < prev.graphicsDataOffset + prev.data.count {
                shared.insert(prev.id); shared.insert(cur.id)
            }
        }
        return shared
    }

    /// Dry run: what would change, without building anything.
    func planTextureReduction(policy: TextureReductionPolicy) -> [(YTDTexture, TextureReduction.Decision)] {
        let shared = sharedStorageIDs()
        return textures.map { t in
            let decision: TextureReduction.Decision = shared.contains(t.id)
                ? TextureReduction.Decision.keep("shares storage with another texture")
                : TextureReduction.decide(t, policy: policy)
            return (t, decision)
        }
    }

    func reduceTextures(policy: TextureReductionPolicy, onTexture: () -> Void = {}) throws -> TextureReductionResult {
        guard policy.maxEdge >= 64, policy.maxEdge <= 16384, policy.minEdge >= 4 else {
            throw YTDError("Texture limits must be between 64 and 16384 px (minimum edge at least 4 px).")
        }
        var patched = resourceData
        var entries: [TextureReductionEntry] = []
        var plans: [Int: TextureReduction.Plan] = [:]
        var expected: [Int: Data] = [:]

        for (t, decision) in planTextureReduction(policy: policy) {
            switch decision {
            case .keep(let reason):
                entries.append(TextureReductionEntry(id: t.id, name: t.name, format: t.formatName,
                                                     oldWidth: t.width, oldHeight: t.height, newWidth: t.width, newHeight: t.height,
                                                     oldBytes: t.data.count, newBytes: t.data.count, reduced: false, reason: reason))
            case .reduce(var p):
                try Task.checkCancellation()
                defer { onTexture() }
                let start = t.graphicsDataOffset
                guard start >= systemSize, start + p.oldBytes <= patched.count, t.metadataOffset + 0x60 <= patched.count else {
                    throw YTDError("Texture \(t.name) storage is outside the resource. Nothing was exported.")
                }
                var tail = patched.subdata(in: (start + p.skipBytes)..<(start + p.oldBytes))
                var quality = ""
                var reencoded = false
                if p.resample && policy.filteredResample && TextureCodec.canCode(t.format) {
                    // Decode → filter → encode; checked against the filtered reference and for lost transparency.
                    if let r = TextureReencoder.rebuild(top: tail, format: t.format, width: t.width, height: t.height,
                                                        newWidth: p.newWidth, newHeight: p.newHeight, mips: p.newMips, kind: t.contentKind,
                                                        // Formats with no block-refit fallback (DXT3) take the encoder's result as it is.
                                                        minPSNR: TextureReduction.resampleFormats.contains(t.format) ? 20 : 0),
                       !(r.transparentBefore > 0.01 && abs(r.transparentAfter - r.transparentBefore) > 0.15) {
                        tail = r.levels.reduce(into: Data()) { $0.append($1.data) }
                        quality = String(format: "re-encoded (%@), %.1f dB", t.contentKind.rawValue, r.minPSNR) + (p.newMips > 1 ? ", \(p.newMips) mip levels generated" : "")
                        reencoded = true
                    } else if p.newMips > 1 {
                        // The chain can't be produced safely: fall back to one resized level.
                        p.newMips = 1
                        let one = TextureFormatInfo.levelBytes(format: t.format, width: p.newWidth, height: p.newHeight) ?? p.newBytes
                        p.newBytes = p.convert ? one / 2 : one
                    }
                }
                if p.resample && !reencoded {
                    guard TextureReduction.resampleFormats.contains(t.format) else { throw YTDError("Texture \(t.name) cannot be resized. Nothing was exported.") }
                    quality = "block refit (encoder check failed or turned off)"
                    for i in 0..<p.drop {
                        guard let half = TextureReduction.halveLevel(tail, format: t.format, width: t.width >> i, height: t.height >> i) else {
                            throw YTDError("Texture \(t.name) cannot be resized. Nothing was exported.")
                        }
                        tail = half
                    }
                }
                if p.convert {
                    tail = TextureReduction.dxt5ToDXT1(tail)
                    patched.writeUInt32LE(TextureReduction.dxt1, at: t.metadataOffset + 0x58)
                }
                guard tail.count == p.newBytes else { throw YTDError("Texture \(t.name) produced an unexpected size. Nothing was exported.") }
                expected[t.id] = tail
                patched.replaceSubrange(start..<(start + p.newBytes), with: tail)
                patched.replaceSubrange((start + p.newBytes)..<(start + p.oldBytes), with: Data(count: p.oldBytes - p.newBytes))
                patched.writeUInt16LE(UInt16(p.newWidth), at: t.metadataOffset + 0x50)
                patched.writeUInt16LE(UInt16(p.newHeight), at: t.metadataOffset + 0x52)
                patched.writeUInt16LE(UInt16(p.newStride), at: t.metadataOffset + 0x56)
                patched[t.metadataOffset + 0x5D] = UInt8(p.newMips)
                plans[t.id] = p
                entries.append(TextureReductionEntry(id: t.id, name: t.name, format: t.formatName + (p.convert ? " → DXT1 / BC1 (opaque)" : ""),
                                                     oldWidth: t.width, oldHeight: t.height, newWidth: p.newWidth, newHeight: p.newHeight,
                                                     oldBytes: p.oldBytes, newBytes: p.newBytes, reduced: true, reason: "", quality: quality))
            }
        }
        guard !plans.isEmpty else {
            let why = Dictionary(grouping: entries, by: \.reason).map { "\($0.value.count)× \($0.key)" }.sorted().joined(separator: ", ")
            throw YTDError("No texture could be reduced (\(why)).")
        }

        // Re-lay-out the graphics segment so the DECLARED graphics memory (RSC7 page flags, copied into the
        // RPF table of contents) shrinks with the textures. Without this the game still allocates the
        // original pages and reports the original memory requirement.
        var finalResource = patched
        var header = Data(originalFile.prefix(16))
        let repackNote: String
        if let blocker = repackBlocker() {
            repackNote = "declared graphics memory unchanged (\(blocker))"
        } else {
            var blocks: [Int: Data] = [:]
            for t in textures { blocks[t.id] = expected[t.id] ?? t.data }
            if let r = try repackGraphics(patched, blocks: blocks) {
                finalResource = r.resource
                header.replaceSubrange(12..<16, with: withUnsafeBytes(of: r.graphicsFlags.littleEndian) { Data($0) })
                repackNote = "declared graphics memory \(declaredGraphicsBytes) → \(Self.resourceSizeFromFlags(r.graphicsFlags)) bytes"
            } else {
                repackNote = "declared graphics memory unchanged (no smaller page layout exists)"
            }
        }
        var rebuilt = header
        rebuilt.append(try Self.deflateRaw(finalResource))

        // Full re-parse validation: the rebuilt file is inflated once, must reproduce the final resource
        // byte-for-byte, must parse again, and every texture must be exactly what the plan says
        // (reduced textures keep byte-identical surviving mip levels). One inflate serves both checks.
        let reopened = try YTDDocument.open(url: sourceURL, data: rebuilt, allowEmbedded: isEmbedded)
        guard reopened.resourceData == finalResource else {
            throw YTDError("Rebuilt YTD failed its decompression round-trip check.")
        }
        guard reopened.textures.count == textures.count else { throw YTDError("Texture count changed after rebuild.") }
        if finalResource.count != patched.count {
            // Only the texture data pointers may differ in the system segment.
            var a = patched.prefix(systemSize), b = finalResource.prefix(systemSize)
            if let c = pageMapGraphicsCountOffset() {
                guard Int(finalResource[c]) == RSC7PageLayout.pageCount(Self.resourceFlags(rebuilt)) else { throw YTDError("Page map count does not match the new page flags. Nothing was exported.") }
                a[c] = 0; b[c] = 0
            }
            for t in textures {
                a.replaceSubrange((t.metadataOffset + 0x70)..<(t.metadataOffset + 0x78), with: Data(count: 8))
                b.replaceSubrange((t.metadataOffset + 0x70)..<(t.metadataOffset + 0x78), with: Data(count: 8))
            }
            guard a == b else { throw YTDError("Repacking changed system data other than texture pointers. Nothing was exported.") }
            guard reopened.declaredGraphicsBytes < declaredGraphicsBytes else { throw YTDError("Repacked layout is not smaller. Nothing was exported.") }
        }
        for (old, new) in zip(textures, reopened.textures) {
            let convertedFormat = plans[old.id]?.convert == true ? TextureReduction.dxt1 : old.format
            guard old.name == new.name, new.format == convertedFormat, old.metadataOffset == new.metadataOffset else { throw YTDError("Texture identity changed for \(old.name).") }
            if let p = plans[old.id] {
                guard new.width == p.newWidth, new.height == p.newHeight, new.mipLevels == p.newMips,
                      new.stride == p.newStride,
                      new.data == expected[old.id],
                      p.resample || p.convert || new.data == old.data.subdata(in: p.skipBytes..<old.data.count) else {
                    throw YTDError("Validation failed for \(old.name): reduced texture does not match its plan. Nothing was exported.")
                }
            } else {
                // Textures of unknown layout are sized "up to the next block", which can include padding after a repack.
                let same = old.estimatedGPUBytes == nil ? new.data.starts(with: old.data) : new.data == old.data
                guard new.width == old.width, new.height == old.height, new.mipLevels == old.mipLevels, same else {
                    throw YTDError("Validation failed for \(old.name): an untouched texture changed. Nothing was exported.")
                }
            }
        }
        return TextureReductionResult(data: rebuilt, entries: entries, originalFileBytes: originalFile.count, rebuiltFileBytes: rebuilt.count,
                                      declaredGraphicsBefore: declaredGraphicsBytes, declaredGraphicsAfter: reopened.declaredGraphicsBytes,
                                      repackNote: repackNote)
    }
}

enum DDSExporter {
    /// Wraps a stored mip chain in a DDS header without re-encoding. nil = unknown format.
    static func file(format: UInt32, width: Int, height: Int, mips: Int, data: Data) -> Data? {
        var flags: UInt32 = 4, fourCC = format, bits: UInt32 = 0
        var masks: [UInt32] = [0, 0, 0, 0]
        func plain(_ f: UInt32, _ b: UInt32, _ m: [UInt32]) { flags = f; fourCC = 0; bits = b; masks = m }
        switch format {
        case 0x31545844, 0x33545844, 0x35545844, 0x31495441, 0x32495441: break
        case 0x20374342: fourCC = 0x30315844 // "DX10"
        case 21: plain(0x41, 32, [0xFF0000, 0xFF00, 0xFF, 0xFF000000])
        case 22: plain(0x40, 32, [0xFF0000, 0xFF00, 0xFF, 0])
        case 32: plain(0x41, 32, [0xFF, 0xFF00, 0xFF0000, 0xFF000000])
        case 23: plain(0x40, 16, [0xF800, 0x7E0, 0x1F, 0])
        case 25: plain(0x41, 16, [0x7C00, 0x3E0, 0x1F, 0x8000])
        case 26: plain(0x41, 16, [0xF00, 0xF0, 0xF, 0xF000])
        case 28: plain(0x2, 8, [0, 0, 0, 0xFF])
        case 50: plain(0x20000, 8, [0xFF, 0, 0, 0])
        default: return nil
        }
        var h = [UInt32](repeating: 0, count: 32)
        h[0] = 0x20534444; h[1] = 124; h[2] = mips > 1 ? 0x21007 : 0x1007
        h[3] = UInt32(height); h[4] = UInt32(width); h[7] = UInt32(mips)
        h[19] = 32; h[20] = flags; h[21] = fourCC; h[22] = bits
        for i in 0..<4 { h[23 + i] = masks[i] }
        h[27] = mips > 1 ? 0x401008 : 0x1000
        if format == 0x20374342 { h += [98, 3, 0, 1, 0] }
        var out = Data()
        for v in h { withUnsafeBytes(of: v.littleEndian) { out.append(contentsOf: $0) } }
        out.append(data)
        return out
    }
}

// MARK: - RSC7 graphics-segment repacking (the DECLARED graphics memory)
//
// The game does not size a resource from its texture headers: it allocates the pages that the RSC7 page
// flags declare (the same flags are copied into the RPF table of contents). Reducing pixel data in place
// and zero-filling the freed bytes therefore makes the FILE smaller (zeros compress) while the declared
// graphics memory stays exactly the same. To make the requirement itself smaller, the texture data blocks
// are re-laid-out into the fewest/smallest pages and new graphics flags are written.
//
// Page flag layout (as read by resourceSizeFromFlags): bits 0-3 base shift (base = 0x200 << shift),
// then page counts per size multiple: ×256 bit 4 (max 1), ×128 bits 5-6 (3), ×64 bits 7-10 (15),
// ×32 bits 11-16 (63), ×16 bits 17-23 (127), ×8 bit 24, ×4 bit 25, ×2 bit 26, ×1 bit 27 (1 each).
// bits 28-31 carry resource-version bits and are preserved. Pages are laid out largest first; a block
// never crosses a page boundary.
enum RSC7PageLayout {
    static let multipliers = [256, 128, 64, 32, 16, 8, 4, 2, 1]
    static let maxCounts = [1, 3, 15, 63, 127, 1, 1, 1, 1]
    static let countShifts: [UInt32] = [4, 5, 7, 11, 17, 24, 25, 26, 27]

    struct Layout: Equatable {
        /// Page flags without the version nibble (bits 28-31 are 0).
        let flags: UInt32
        let totalBytes: Int
        /// Offset of each input block (same order as the input sizes).
        let offsets: [Int]
    }

    static func flags(baseShift: Int, counts: [Int]) -> UInt32 {
        var f = UInt32(baseShift)
        for (i, c) in counts.enumerated() { f |= UInt32(c) << countShifts[i] }
        return f
    }

    static func align(_ v: Int, _ a: Int) -> Int { (v + a - 1) / a * a }

    /// Tiers used when writing: ×256…×16 only, like CodeWalker's resource builder (AssignPositions2), whose
    /// output is known to load in the game. The single-page ×8/×4/×2/×1 tiers are read but never written.
    static let writableTiers = 0..<5
    /// The game's limit on pages per resource (system + graphics), as enforced by CodeWalker.
    static let maxTotalPages = 128

    static func pageCount(_ flags: UInt32) -> Int {
        (0..<9).reduce(0) { $0 + Int((flags >> countShifts[$1]) & UInt32(maxCounts[$1])) }   // max count == bit mask
    }

    /// Packs blocks best fit, largest first, for every base page size and three ways of opening a new page
    /// (the tightest class that holds the block, the class the largest block needs, the largest class with a page
    /// left), shrinks every page to the smallest class that still holds it, and keeps the layout with the fewest
    /// bytes, then the fewest pages (the method ragekit documents, measured against the game's own files).
    /// nil when no valid layout has at most `maxPages` pages.
    static func pack(_ sizes: [Int], alignment: Int = 256, maxPages: Int = maxTotalPages) -> Layout? {
        guard !sizes.isEmpty, sizes.allSatisfy({ $0 > 0 }), alignment > 0, maxPages > 0 else { return nil }
        let order = sizes.indices.sorted { sizes[$0] != sizes[$1] ? sizes[$0] > sizes[$1] : $0 < $1 }
        var best: (layout: Layout, pages: Int)?
        for shift in 0..<16 {
            let base = 0x200 << shift
            guard sizes[order[0]] <= base * 256 else { continue }
            for strategy in 0..<3 {
                guard let (layout, pages) = pack(sizes, order: order, base: base, shift: shift, alignment: alignment, strategy: strategy),
                      pages <= maxPages else { continue }
                if best == nil || layout.totalBytes < best!.layout.totalBytes || (layout.totalBytes == best!.layout.totalBytes && pages < best!.pages) {
                    best = (layout, pages)
                }
            }
        }
        return best?.layout
    }

    private static func pack(_ sizes: [Int], order: [Int], base: Int, shift: Int, alignment: Int, strategy: Int) -> (Layout, Int)? {
        struct Page { var tier: Int; var used: Int }
        var pages: [Page] = [], counts = [Int](repeating: 0, count: 9)
        var place = [Int](repeating: 0, count: sizes.count), inPage = [Int](repeating: 0, count: sizes.count)
        let largestTier = writableTiers.reversed().first { base * multipliers[$0] >= sizes[order[0]] } ?? 0
        for b in order {
            let s = sizes[b]
            var chosen = -1, slack = Int.max
            for (i, p) in pages.enumerated() {
                let at = align(p.used, alignment), cap = base * multipliers[p.tier]
                if at + s <= cap, cap - (at + s) < slack { chosen = i; slack = cap - (at + s) }
            }
            if chosen < 0 {
                let fits = writableTiers.filter { base * multipliers[$0] >= s && counts[$0] < maxCounts[$0] }
                let tier: Int?
                switch strategy {
                case 0: tier = fits.max()                                    // tightest class that holds the block
                case 1: tier = fits.contains(largestTier) ? largestTier : fits.max()   // the class the largest block needs
                default: tier = fits.min()                                   // largest class with a page left
                }
                guard let tier else { return nil }
                counts[tier] += 1; pages.append(Page(tier: tier, used: 0)); chosen = pages.count - 1
            }
            let at = align(pages[chosen].used, alignment)
            place[b] = chosen; inPage[b] = at; pages[chosen].used = at + s
        }
        // Shrink each page to the smallest free class that still holds what was placed in it.
        for i in pages.indices.sorted(by: { pages[$0].used > pages[$1].used }) {
            counts[pages[i].tier] -= 1
            let tier = writableTiers.reversed().first { base * multipliers[$0] >= pages[i].used && counts[$0] < maxCounts[$0] } ?? pages[i].tier
            pages[i].tier = tier; counts[tier] += 1
        }
        let total = pages.reduce(0) { $0 + base * multipliers[$1.tier] }
        let pageOrder = pages.indices.sorted { pages[$0].tier != pages[$1].tier ? pages[$0].tier < pages[$1].tier : $0 < $1 }   // largest first
        var start = [Int](repeating: 0, count: pages.count), cursor = 0
        for i in pageOrder { start[i] = cursor; cursor += base * multipliers[pages[i].tier] }
        let f = flags(baseShift: shift, counts: counts)
        guard YTDDocument.resourceSizeFromFlags(f) == total, pageCount(f) == pages.count else { return nil }
        return (Layout(flags: f, totalBytes: total, offsets: sizes.indices.map { start[place[$0]] + inPage[$0] }), pages.count)
    }
}

extension YTDDocument {
    /// Graphics memory the resource DECLARES (RSC7 graphics page flags). This is what the game allocates.
    var declaredGraphicsBytes: Int { Self.resourceSizeFromFlags(graphicsFlags) }
    /// Main (system) memory the resource declares.
    var declaredSystemBytes: Int { systemSize }
    var graphicsSegmentBytes: Int { resourceData.count - systemSize }

    /// Offset (in resourceData) of the graphics page count in the resource's page map, or nil when the page map
    /// is not recognised. The root's pointer at +8 leads to the page map (16 bytes + 8 per page); its system and
    /// graphics page counts are bytes 8 and 9 in the game's own files, bytes 0 and 1 in some tool-written files.
    /// The counts must match the page flags.
    func pageMapGraphicsCountOffset() -> Int? {
        guard resourceData.count >= 16 else { return nil }
        let ptr = resourceData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self).littleEndian }
        guard ptr >= 0x5000_0000, ptr < 0x5000_0000 + UInt64(systemSize) else { return nil }
        let at = Int(ptr - 0x5000_0000)
        let sys = RSC7PageLayout.pageCount(systemFlags), gfx = RSC7PageLayout.pageCount(graphicsFlags)
        let need = 16 + 8 * (sys + gfx)
        guard at + need <= systemSize, sys < 256, gfx < 256 else { return nil }
        if Int(resourceData[at + 8]) == sys && Int(resourceData[at + 9]) == gfx { return at + 9 }
        if Int(resourceData[at]) == sys && Int(resourceData[at + 1]) == gfx { return at + 1 }
        return nil
    }

    /// Why the graphics segment of this document cannot be re-laid-out, or nil when it can: textures must not
    /// share storage, the page map must be recognised, and the only graphics pointers in the system segment must
    /// be the texture data pointers (GTA V keeps vertex/index buffers in the system segment, so drawables,
    /// fragments and particle dictionaries qualify too when this check passes).
    func repackBlocker() -> String? {
        guard !textures.isEmpty else { return "no textures" }
        guard pageMapGraphicsCountOffset() != nil else { return "the resource's page map is not recognised" }
        guard Set(textures.map(\.graphicsDataOffset)).count == textures.count, sharedStorageIDsPublic().isEmpty else { return "textures share storage" }
        let gsize = graphicsSegmentBytes
        let known = Set(textures.map { $0.metadataOffset + 0x70 })
        var o = 0
        let foreign: Bool = resourceData.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
            while o + 8 <= systemSize {
                let v = raw.loadUnaligned(fromByteOffset: o, as: UInt64.self).littleEndian
                if v >= 0x6000_0000 && v < 0x6000_0000 + UInt64(gsize) && !known.contains(o) { return true }
                o += 8
            }
            return false
        }
        return foreign ? "the system segment holds graphics pointers other than texture data" : nil
    }

    func sharedStorageIDsPublic() -> Set<Int> {
        let sorted = textures.sorted { $0.graphicsDataOffset < $1.graphicsDataOffset }
        var shared = Set<Int>()
        for i in sorted.indices.dropFirst() where sorted[i].graphicsDataOffset < sorted[i - 1].graphicsDataOffset + sorted[i - 1].data.count {
            shared.insert(sorted[i - 1].id); shared.insert(sorted[i].id)
        }
        return shared
    }

    /// Alignment used by the source file for texture data (the largest power of two, 16…4096, dividing every
    /// texture's offset), so the repacked layout never aligns blocks more loosely than the original did.
    /// Graphics pages a repacked layout may use: no more than the original (the page map has exactly that many
    /// slots) and within the game's 128-page limit.
    var maxGraphicsPages: Int {
        min(RSC7PageLayout.pageCount(graphicsFlags), RSC7PageLayout.maxTotalPages - RSC7PageLayout.pageCount(systemFlags))
    }

    func textureDataAlignment() -> Int {
        var a = 4096
        for t in textures {
            let off = t.graphicsDataOffset - systemSize
            while a > 16 && off % a != 0 { a /= 2 }
        }
        return max(16, a)
    }

    /// Re-lays-out the graphics segment of `resource` (system bytes + graphics bytes, same layout as
    /// resourceData) with each texture's block taken from `blocks` (its final pixel data), and returns the
    /// new resource bytes and the new graphics flags (version nibble preserved). nil when the layout would
    /// not be smaller than the current declaration.
    func repackGraphics(_ resource: Data, blocks: [Int: Data]) throws -> (resource: Data, graphicsFlags: UInt32)? {
        let sizes = textures.map { blocks[$0.id]?.count ?? $0.data.count }
        guard let countAt = pageMapGraphicsCountOffset() else { return nil }
        guard let layout = RSC7PageLayout.pack(sizes, alignment: textureDataAlignment(), maxPages: maxGraphicsPages) else { return nil }
        guard layout.totalBytes < declaredGraphicsBytes else { return nil }
        var out = Data(resource.prefix(systemSize))
        out[countAt] = UInt8(RSC7PageLayout.pageCount(layout.flags))
        out.append(Data(count: layout.totalBytes))
        for (i, t) in textures.enumerated() {
            let block = blocks[t.id] ?? t.data
            let at = systemSize + layout.offsets[i]
            out.replaceSubrange(at..<(at + block.count), with: block)
            var p = (UInt64(0x6000_0000) + UInt64(layout.offsets[i])).littleEndian
            withUnsafeBytes(of: &p) { out.replaceSubrange((t.metadataOffset + 0x70)..<(t.metadataOffset + 0x78), with: $0) }
        }
        return (out, layout.flags | (graphicsFlags & 0xF000_0000))
    }

    /// Lossless repack of an unmodified dictionary (no pixel changes): only the declared graphics memory
    /// shrinks, when the original layout wasted pages. nil when it cannot be made smaller.
    static func resourceFlags(_ file: Data) -> UInt32 {
        file.count >= 16 ? file.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian } : 0
    }

    func repackedWithoutChanges() throws -> Data? {
        guard repackBlocker() == nil, let r = try repackGraphics(resourceData, blocks: [:]) else { return nil }
        var file = Data(originalFile.prefix(12))
        withUnsafeBytes(of: r.graphicsFlags.littleEndian) { file.append(contentsOf: $0) }
        file.append(try Self.deflateRaw(r.resource))
        let check = try YTDDocument.open(url: sourceURL, data: file)
        guard check.textures.count == textures.count else { throw YTDError("Repack validation failed: texture count changed.") }
        for (a, b) in zip(textures, check.textures) {
            guard a.name == b.name, a.width == b.width, a.height == b.height, a.format == b.format, a.mipLevels == b.mipLevels,
                  a.estimatedGPUBytes == nil ? b.data.starts(with: a.data) : b.data == a.data else {
                throw YTDError("Repack validation failed for \(a.name).")
            }
        }
        guard check.declaredGraphicsBytes < declaredGraphicsBytes else { return nil }
        return file
    }
}

extension YTDDocument {
    /// Declared graphics memory this dictionary would have after `plan` is applied (the same packer the
    /// rebuild uses). Equal to the current declaration when the segment cannot be repacked.
    func predictedDeclaredGraphics(after plan: [(YTDTexture, TextureReduction.Decision)]) -> Int {
        guard repackBlocker() == nil else { return declaredGraphicsBytes }
        let sizes = plan.map { item -> Int in if case .reduce(let p) = item.1 { return p.newBytes }; return item.0.data.count }
        guard let l = RSC7PageLayout.pack(sizes, alignment: textureDataAlignment(), maxPages: maxGraphicsPages) else { return declaredGraphicsBytes }
        return min(l.totalBytes, declaredGraphicsBytes)
    }
}

/// One texture's properties before and after optimisation, as re-read from the written file.
struct TextureChange: Codable, Equatable {
    let name: String
    let formatBefore: String, formatAfter: String
    let widthBefore: Int, heightBefore: Int, widthAfter: Int, heightAfter: Int
    let mipsBefore: Int, mipsAfter: Int
    let bytesBefore: Int, bytesAfter: Int
    /// Empty when changed; otherwise why it was kept.
    let keptReason: String
    var changed: Bool { widthAfter != widthBefore || heightAfter != heightBefore || formatAfter != formatBefore || mipsAfter != mipsBefore }
    var line: String {
        "\(name): \(widthBefore)×\(heightBefore) \(formatBefore) \(mipsBefore) mip(s) \(GraphicsBudget.mb(bytesBefore))"
            + (changed ? " → \(widthAfter)×\(heightAfter) \(formatAfter) \(mipsAfter) mip(s) \(GraphicsBudget.mb(bytesAfter))" : " — kept (\(keptReason.isEmpty ? "unchanged" : keptReason))")
    }

    /// Compares two parsed copies of the same dictionary texture by texture (matched by name).
    static func compare(_ before: YTDDocument, _ after: YTDDocument, reasons: [String: String] = [:]) -> [TextureChange] {
        var byName: [String: YTDTexture] = [:]
        for t in after.textures where byName[t.name.lowercased()] == nil { byName[t.name.lowercased()] = t }
        return before.textures.map { o in
            let n = byName[o.name.lowercased()] ?? o
            return TextureChange(name: o.name, formatBefore: o.formatName, formatAfter: n.formatName,
                                 widthBefore: o.width, heightBefore: o.height, widthAfter: n.width, heightAfter: n.height,
                                 mipsBefore: o.mipLevels, mipsAfter: n.mipLevels,
                                 bytesBefore: o.estimatedGPUBytes ?? o.data.count, bytesAfter: n.estimatedGPUBytes ?? n.data.count,
                                 keptReason: reasons[o.name.lowercased()] ?? "")
        }
    }
}
