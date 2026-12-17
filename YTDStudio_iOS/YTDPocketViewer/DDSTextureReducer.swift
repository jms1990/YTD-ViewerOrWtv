import Foundation

/// Reduces loose DirectDraw Surface (.dds) textures the same way YTD textures are reduced: by dropping
/// the largest mip levels (no re-encoding) or, for textures without mipmaps, by halving formats that
/// BlockResampler supports. Layout follows Microsoft's public DDS documentation (DDS_HEADER and
/// DDS_HEADER_DXT10). Cube maps, volume textures, texture arrays and unknown formats are preserved.
struct DDSTexture {
    let width: Int, height: Int, mipCount: Int
    /// Format code in the same numbering as YTD textures (FourCC or D3DFORMAT), see TextureFormatInfo.
    let format: UInt32
    let dataOffset: Int
    let headerFlags: UInt32
    let isDX10: Bool
    let preserveReason: String?

    var formatName: String { TextureFormatInfo.name(format) }
    var chainBytes: Int? { TextureFormatInfo.chainBytes(format: format, width: width, height: height, mips: mipCount) }

    static let magic: UInt32 = 0x2053_4444 // "DDS "

    static func parse(_ d: Data) -> DDSTexture? {
        func r(_ o: Int) -> UInt32 { (try? d.u32(o)) ?? 0 }
        guard d.count >= 128, r(0) == magic, r(4) == 124 else { return nil }
        let flags = r(8)
        let height = Int(r(12)), width = Int(r(16)), depth = Int(r(24))
        let mips = max(1, Int(r(28)))
        let pfFlags = r(80), fourCC = r(84), bits = Int(r(88))
        let caps2 = r(112)
        var reason: String? = nil
        if caps2 & 0x200 != 0 { reason = "cube map" }
        if caps2 & 0x200000 != 0 || depth > 1 { reason = "volume texture" }
        var format: UInt32 = 0
        var offset = 128, dx10 = false
        if pfFlags & 0x4 != 0 {
            switch fourCC {
            case 0x30315844: // "DX10"
                guard d.count >= 148 else { return nil }
                dx10 = true; offset = 148
                let dxgi = r(128), misc = r(136), arraySize = r(140)
                if misc & 0x4 != 0 { reason = "cube map" }
                if arraySize > 1 { reason = "texture array" }
                switch dxgi {
                case 70, 71, 72: format = 0x31545844
                case 73, 74, 75: format = 0x33545844
                case 76, 77, 78: format = 0x35545844
                case 79, 80, 81: format = 0x31495441
                case 82, 83, 84: format = 0x32495441
                case 97, 98, 99: format = 0x20374342
                case 27, 28, 29: format = 32   // R8G8B8A8 -> A8B8G8R8 byte order
                case 87, 90, 91: format = 21   // B8G8R8A8 -> A8R8G8B8 byte order
                case 88, 92, 93: format = 22
                case 61, 62, 63, 64: format = 50
                case 65: format = 28
                default: format = 0; reason = reason ?? "DXGI format \(dxgi) not supported for reduction"
                }
            case 0x31545844, 0x33545844, 0x35545844, 0x31495441, 0x32495441: format = fourCC
            case 0x55344342: format = 0x31495441 // "BC4U"
            case 0x55354342: format = 0x32495441 // "BC5U"
            case 0x32545844, 0x34545844: format = fourCC; reason = reason ?? "premultiplied DXT2/DXT4 not supported"
            default: format = fourCC; reason = reason ?? "format not supported for reduction"
            }
        } else if pfFlags & 0x40 != 0 && bits == 32 {
            format = r(92) == 0x00FF_0000 ? (pfFlags & 0x1 != 0 ? 21 : 22) : 32
        } else if pfFlags & 0x20000 != 0 && bits == 8 {
            format = 50
        } else if pfFlags & 0x20000 != 0 && bits == 16 && pfFlags & 0x1 != 0 {
            format = 51
        } else if pfFlags & 0x2 != 0 && bits == 8 {
            format = 28
        } else {
            reason = reason ?? "uncompressed layout (\(bits)-bit) not supported for reduction"
        }
        guard width > 0, height > 0 else { return nil }
        return DDSTexture(width: width, height: height, mipCount: mips, format: format, dataOffset: offset,
                          headerFlags: flags, isDX10: dx10, preserveReason: reason)
    }
}

enum DDSTextureReducer {
    struct Result {
        let data: Data
        let oldWidth: Int, oldHeight: Int, newWidth: Int, newHeight: Int
        let oldBytes: Int, newBytes: Int
        var summary: String { "\(oldWidth)×\(oldHeight) -> \(newWidth)×\(newHeight)" }
    }
    enum Decision { case reduce(drop: Int, resample: Bool, newWidth: Int, newHeight: Int), keep(String) }

    static func decide(_ t: DDSTexture, name: String, dataBytes: Int, policy: TextureReductionPolicy) -> Decision {
        if let r = t.preserveReason { return .keep(r) }
        guard let fmt = TextureFormatInfo.layout(t.format) else { return .keep("format not supported for reduction") }
        let n = ((name as NSString).lastPathComponent as NSString).deletingPathExtension.lowercased()
        if policy.preserveNormalMaps && (t.format == 0x32495441 || ["_n", "_nm", "_nrm", "_normal", "_bump"].contains { n.hasSuffix($0) }) {
            return .keep("normal map preserved by setting")
        }
        if policy.preserveSpecularMaps && ["_s", "_spec", "_specular"].contains(where: { n.hasSuffix($0) }) { return .keep("specular map preserved by setting") }
        let limit = (n.contains("decal") ? policy.decalMaxEdge : nil) ?? policy.maxEdge
        guard max(t.width, t.height) > limit else { return .keep("already within limit") }
        guard let total = t.chainBytes, total <= dataBytes else { return .keep("mip layout does not match stored size") }
        let single = t.mipCount == 1
        if single {
            guard policy.resample else { return .keep("no mip chain (enable resizing of textures without mipmaps)") }
            guard TextureReduction.resampleFormats.contains(t.format) else { return .keep("no mip chain and \(t.formatName) cannot be resized without a full encoder") }
            guard !fmt.blockCompressed || (t.width % 4 == 0 && t.height % 4 == 0) else { return .keep("no mip chain and size is not a multiple of 4") }
        }
        let floorEdge = max(policy.minEdge, fmt.blockCompressed ? 4 : 1)
        var w = t.width, h = t.height, drop = 0
        while max(w, h) > limit, drop < (single ? 8 : t.mipCount - 1) {
            let nw = max(1, w / 2), nh = max(1, h / 2)
            if min(nw, nh) < floorEdge { break }
            if single && ((fmt.blockCompressed && (nw % 4 != 0 || nh % 4 != 0)) || w % 2 != 0 || h % 2 != 0) { break }
            w = nw; h = nh; drop += 1
        }
        guard drop > 0 else { return .keep("minimum edge \(policy.minEdge)px reached") }
        return .reduce(drop: drop, resample: single, newWidth: w, newHeight: h)
    }

    /// Returns nil when nothing is reduced. The output is re-parsed and checked before it is returned.
    static func reduce(_ data: Data, name: String, policy: TextureReductionPolicy) throws -> Result? {
        guard let t = DDSTexture.parse(data) else { throw YTDError("Not a readable DDS file.") }
        let payload = data.count - t.dataOffset
        guard case .reduce(let drop, let resample, let nw, let nh) = decide(t, name: name, dataBytes: payload, policy: policy) else { return nil }
        guard let fmt = TextureFormatInfo.layout(t.format) else { return nil }
        let sizes = TextureReduction.levelSizes(width: t.width, height: t.height, mips: t.mipCount, bytesPerBlock: fmt.bytesPerBlock, blockCompressed: fmt.blockCompressed)
        let chain = sizes.reduce(0, +)
        var body: Data
        let newMips: Int
        if resample {
            body = data.subdata(in: (data.startIndex + t.dataOffset)..<(data.startIndex + t.dataOffset + sizes[0]))
            for i in 0..<drop {
                guard let half = TextureReduction.halveLevel(body, format: t.format, width: t.width >> i, height: t.height >> i) else {
                    throw YTDError("\(t.formatName) cannot be resized.")
                }
                body = half
            }
            newMips = 1
        } else {
            let skip = sizes[..<drop].reduce(0, +)
            body = data.subdata(in: (data.startIndex + t.dataOffset + skip)..<(data.startIndex + t.dataOffset + chain))
            newMips = t.mipCount - drop
        }
        var header = data.subdata(in: data.startIndex..<(data.startIndex + t.dataOffset))
        header.writeUInt32LE(UInt32(nh), at: 12)
        header.writeUInt32LE(UInt32(nw), at: 16)
        let level0 = TextureFormatInfo.levelBytes(format: t.format, width: nw, height: nh) ?? 0
        if t.headerFlags & 0x80000 != 0 { header.writeUInt32LE(UInt32(level0), at: 20) }
        else if t.headerFlags & 0x8 != 0 { header.writeUInt32LE(UInt32(nw * fmt.bytesPerBlock), at: 20) }
        header.writeUInt32LE(UInt32(newMips), at: 28)
        let out = header + body
        // Validate: the new file parses with the planned size and its chain exactly fills the payload.
        guard let check = DDSTexture.parse(out), check.width == nw, check.height == nh, check.mipCount == newMips,
              check.format == t.format, check.chainBytes == out.count - check.dataOffset else {
            throw YTDError("Reduced DDS failed validation; original kept.")
        }
        return Result(data: out, oldWidth: t.width, oldHeight: t.height, newWidth: nw, newHeight: nh, oldBytes: chain, newBytes: body.count)
    }
}
