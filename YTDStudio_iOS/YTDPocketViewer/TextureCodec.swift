import Foundation

// MARK: - Texture codec: decode, filter, encode (BC1/BC2/BC3/BC4/BC5 and 8/16/32-bit uncompressed)
//
// Why: dropping top mip levels (YTDMipOptimizer) is lossless but needs a mip chain. Textures stored without one,
// textures whose chain must be rebuilt, and reconstruction need the pixels themselves: decode → filter in the right
// colour space → encode to the SAME format the game expects. The block layouts are the public Direct3D BC1–BC5
// definitions (Microsoft "Block Compression" documentation); the encoder is original: principal-axis endpoints
// refined by least squares, evaluated against the bounding-box fit, best kept.
//
// Not encoded: BC7 (mode search not implemented) and 10-bit formats. Those textures are left unchanged.

/// Straight-alpha RGBA, 8 bits per channel, row-major.
struct RGBAImage: Equatable {
    var width: Int, height: Int
    var pixels: [UInt8]
    init(width: Int, height: Int, pixels: [UInt8]) { self.width = width; self.height = height; self.pixels = pixels }
    init(width: Int, height: Int) { self.init(width: width, height: height, pixels: [UInt8](repeating: 0, count: width * height * 4)) }

    /// Fraction of texels with alpha below 128.
    var transparentFraction: Double {
        guard width * height > 0 else { return 0 }
        var n = 0
        for i in stride(from: 3, to: pixels.count, by: 4) where pixels[i] < 128 { n += 1 }
        return Double(n) / Double(width * height)
    }
    var hasNonOpaqueAlpha: Bool { stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] < 255 } }
}

/// How a texture's values are interpreted when filtered.
enum TextureContentKind: String, Codable {
    /// sRGB colour (diffuse, decals): filtered in linear light with premultiplied alpha.
    case color
    /// Data stored linearly (specular, masks, height): filtered as stored, alpha premultiplied.
    case data
    /// Tangent-space normal map in R/G (BC5 or DXT5 with *_n name): X/Y unpacked, Z reconstructed, renormalised.
    case normal
}

enum TextureCodec {
    static let dxt1: UInt32 = 0x31545844, dxt3: UInt32 = 0x33545844, dxt5: UInt32 = 0x35545844
    static let bc4: UInt32 = 0x31495441, bc5: UInt32 = 0x32495441
    static let formats: Set<UInt32> = [dxt1, dxt3, dxt5, bc4, bc5, 21, 22, 32, 28, 50, 51]
    static func canCode(_ format: UInt32) -> Bool { formats.contains(format) }

    // MARK: Decode

    static func decode(_ data: Data, format: UInt32, width: Int, height: Int) -> RGBAImage? {
        guard width > 0, height > 0, canCode(format), let need = TextureFormatInfo.levelBytes(format: format, width: width, height: height),
              data.count >= need else { return nil }
        var img = RGBAImage(width: width, height: height)
        let src = [UInt8](data.prefix(need))
        img.pixels.withUnsafeMutableBufferPointer { out in
            switch format {
            case dxt1, dxt3, dxt5, bc4, bc5:
                let bw = (width + 3) / 4, bh = (height + 3) / 4, size = format == dxt1 || format == bc4 ? 8 : 16
                var block = [UInt8](repeating: 0, count: 64)
                for by in 0..<bh {
                    for bx in 0..<bw {
                        decodeBlock(src, (by * bw + bx) * size, format: format, into: &block)
                        for i in 0..<16 {
                            let x = bx * 4 + i % 4, y = by * 4 + i / 4
                            guard x < width, y < height else { continue }
                            let o = (y * width + x) * 4
                            out[o] = block[i * 4]; out[o + 1] = block[i * 4 + 1]; out[o + 2] = block[i * 4 + 2]; out[o + 3] = block[i * 4 + 3]
                        }
                    }
                }
            default:
                for p in 0..<(width * height) {
                    let o = p * 4
                    switch format {
                    case 21: out[o] = src[p * 4 + 2]; out[o + 1] = src[p * 4 + 1]; out[o + 2] = src[p * 4]; out[o + 3] = src[p * 4 + 3]
                    case 22: out[o] = src[p * 4 + 2]; out[o + 1] = src[p * 4 + 1]; out[o + 2] = src[p * 4]; out[o + 3] = 255
                    case 32: out[o] = src[p * 4]; out[o + 1] = src[p * 4 + 1]; out[o + 2] = src[p * 4 + 2]; out[o + 3] = src[p * 4 + 3]
                    case 28: out[o] = 255; out[o + 1] = 255; out[o + 2] = 255; out[o + 3] = src[p]
                    case 50: out[o] = src[p]; out[o + 1] = src[p]; out[o + 2] = src[p]; out[o + 3] = 255
                    default: out[o] = src[p * 2]; out[o + 1] = src[p * 2]; out[o + 2] = src[p * 2]; out[o + 3] = src[p * 2 + 1]   // 51 A8L8
                    }
                }
            }
        }
        return img
    }

    private static func rgb565(_ c: Int) -> (Int, Int, Int) {
        let r = (c >> 11) & 31, g = (c >> 5) & 63, b = c & 31
        return ((r << 3) | (r >> 2), (g << 2) | (g >> 4), (b << 3) | (b >> 2))
    }
    private static func alphaPalette(_ a0: Int, _ a1: Int) -> [Int] {
        a0 > a1 ? [a0, a1] + (1...6).map { ((7 - $0) * a0 + $0 * a1 + 3) / 7 }
                : [a0, a1] + (1...4).map { ((5 - $0) * a0 + $0 * a1 + 2) / 5 } + [0, 255]
    }
    private static func colorPalette(_ c0: Int, _ c1: Int, fourColor: Bool) -> [(Int, Int, Int, Int)] {
        let a = rgb565(c0), b = rgb565(c1)
        if fourColor {
            return [(a.0, a.1, a.2, 255), (b.0, b.1, b.2, 255),
                    ((2 * a.0 + b.0 + 1) / 3, (2 * a.1 + b.1 + 1) / 3, (2 * a.2 + b.2 + 1) / 3, 255),
                    ((a.0 + 2 * b.0 + 1) / 3, (a.1 + 2 * b.1 + 1) / 3, (a.2 + 2 * b.2 + 1) / 3, 255)]
        }
        return [(a.0, a.1, a.2, 255), (b.0, b.1, b.2, 255), ((a.0 + b.0) / 2, (a.1 + b.1) / 2, (a.2 + b.2) / 2, 255), (0, 0, 0, 0)]
    }
    private static func bits(_ s: [UInt8], _ o: Int, _ n: Int) -> UInt64 { (0..<n).reduce(UInt64(0)) { $0 | UInt64(s[o + $1]) << (8 * UInt64($1)) } }

    private static func decodeBlock(_ s: [UInt8], _ p: Int, format: UInt32, into out: inout [UInt8]) {
        func channelBlock(_ q: Int) -> [Int] {
            let pal = alphaPalette(Int(s[q]), Int(s[q + 1])), idx = bits(s, q + 2, 6)
            return (0..<16).map { pal[Int((idx >> (3 * UInt64($0))) & 7)] }
        }
        switch format {
        case bc4:
            let v = channelBlock(p)
            for i in 0..<16 { out[i * 4] = UInt8(v[i]); out[i * 4 + 1] = UInt8(v[i]); out[i * 4 + 2] = UInt8(v[i]); out[i * 4 + 3] = 255 }
        case bc5:
            let r = channelBlock(p), g = channelBlock(p + 8)
            for i in 0..<16 { out[i * 4] = UInt8(r[i]); out[i * 4 + 1] = UInt8(g[i]); out[i * 4 + 2] = 0; out[i * 4 + 3] = 255 }
        default:
            let c = format == dxt1 ? p : p + 8
            let c0 = Int(bits(s, c, 2)), c1 = Int(bits(s, c + 2, 2)), idx = bits(s, c + 4, 4)
            let pal = colorPalette(c0, c1, fourColor: format != dxt1 || c0 > c1)
            let alpha: [Int]? = format == dxt5 ? channelBlock(p)
                : format == dxt3 ? (0..<16).map { Int((s[p + $0 / 2] >> (4 * UInt8($0 % 2))) & 15) * 17 } : nil
            for i in 0..<16 {
                let v = pal[Int((idx >> (2 * UInt64(i))) & 3)]
                out[i * 4] = UInt8(v.0); out[i * 4 + 1] = UInt8(v.1); out[i * 4 + 2] = UInt8(v.2)
                out[i * 4 + 3] = UInt8(alpha?[i] ?? v.3)
            }
        }
    }

    // MARK: Encode

    static func encode(_ img: RGBAImage, format: UInt32) -> Data? {
        guard canCode(format), img.width > 0, img.height > 0, img.pixels.count == img.width * img.height * 4 else { return nil }
        let w = img.width, h = img.height, px = img.pixels
        switch format {
        case dxt1, dxt3, dxt5, bc4, bc5:
            let bw = (w + 3) / 4, bh = (h + 3) / 4
            var out = [UInt8](); out.reserveCapacity(bw * bh * (format == dxt1 || format == bc4 ? 8 : 16))
            var block = [Int](repeating: 0, count: 64)
            for by in 0..<bh {
                for bx in 0..<bw {
                    // Texels past the edge repeat the last row/column (they are never sampled).
                    for i in 0..<16 {
                        let x = min(w - 1, bx * 4 + i % 4), y = min(h - 1, by * 4 + i / 4), o = (y * w + x) * 4
                        block[i * 4] = Int(px[o]); block[i * 4 + 1] = Int(px[o + 1]); block[i * 4 + 2] = Int(px[o + 2]); block[i * 4 + 3] = Int(px[o + 3])
                    }
                    switch format {
                    case bc4: out += encodeChannel((0..<16).map { block[$0 * 4] })
                    case bc5: out += encodeChannel((0..<16).map { block[$0 * 4] }); out += encodeChannel((0..<16).map { block[$0 * 4 + 1] })
                    case dxt1: out += encodeColor(block, punchThrough: true, alphaWeighted: false)
                    case dxt3:
                        for i in stride(from: 0, to: 16, by: 2) {
                            let a0 = (block[i * 4 + 3] * 15 + 127) / 255, a1 = (block[(i + 1) * 4 + 3] * 15 + 127) / 255
                            out.append(UInt8(a0 | a1 << 4))
                        }
                        out += encodeColor(block, punchThrough: false, alphaWeighted: true)
                    default:
                        out += encodeChannel((0..<16).map { block[$0 * 4 + 3] })
                        out += encodeColor(block, punchThrough: false, alphaWeighted: true)
                    }
                }
            }
            return Data(out)
        default:
            var out = [UInt8](); out.reserveCapacity(w * h * 4)
            for p in 0..<(w * h) {
                let o = p * 4
                switch format {
                case 21: out += [px[o + 2], px[o + 1], px[o], px[o + 3]]
                case 22: out += [px[o + 2], px[o + 1], px[o], 255]
                case 32: out += [px[o], px[o + 1], px[o + 2], px[o + 3]]
                case 28: out.append(px[o + 3])
                case 50: out.append(luma(px, o))
                default: out.append(luma(px, o)); out.append(px[o + 3])
                }
            }
            return Data(out)
        }
    }

    private static func luma(_ px: [UInt8], _ o: Int) -> UInt8 {
        let r: Int = Int(px[o]) * 77, g: Int = Int(px[o + 1]) * 150, b: Int = Int(px[o + 2]) * 29
        return UInt8((r + g + b + 128) >> 8)
    }

    /// One 8-value channel block (BC4, BC5 half, BC3 alpha). Tries the 8-interpolant mode (with least-squares
    /// refined endpoints) and the 6-interpolant mode with exact 0/255, keeps the lower squared error.
    static func encodeChannel(_ v: [Int]) -> [UInt8] {
        func fit(_ a0: Int, _ a1: Int) -> (err: Int, index: UInt64) {
            let pal = alphaPalette(a0, a1)
            var err = 0, index: UInt64 = 0
            for i in 0..<16 {
                var best = 0, bestD = Int.max
                for k in 0..<8 { let d = abs(pal[k] - v[i]); if d < bestD { bestD = d; best = k } }
                err += bestD * bestD; index |= UInt64(best) << (3 * UInt64(i))
            }
            return (err, index)
        }
        let hi = v.max()!, lo = v.min()!
        func pack(_ a0: Int, _ a1: Int, _ idx: UInt64) -> [UInt8] { [UInt8(a0), UInt8(a1)] + (0..<6).map { UInt8(truncatingIfNeeded: idx >> (8 * UInt64($0))) } }
        if hi == lo { return pack(hi, lo, 0) }
        // 8-interpolant: a0 > a1. Start from the range, then refine endpoints by least squares on the chosen weights.
        var best8 = (a0: hi, a1: lo, f: fit(hi, lo))
        for _ in 0..<2 {
            let w8: [Double] = [1, 0, 6 / 7, 5 / 7, 4 / 7, 3 / 7, 2 / 7, 1 / 7]
            var aa = 0.0, ab = 0.0, bb = 0.0, ax = 0.0, bx = 0.0
            for i in 0..<16 {
                let k = Int((best8.f.index >> (3 * UInt64(i))) & 7)
                let wa = w8[k], wb = 1 - wa
                aa += wa * wa; ab += wa * wb; bb += wb * wb; ax += wa * Double(v[i]); bx += wb * Double(v[i])
            }
            let det = aa * bb - ab * ab
            guard abs(det) > 1e-9 else { break }
            let a0 = Int(((ax * bb - bx * ab) / det).rounded()), a1 = Int(((bx * aa - ax * ab) / det).rounded())
            let c0 = max(0, min(255, a0)), c1 = max(0, min(255, a1))
            guard c0 > c1 else { break }
            let f = fit(c0, c1)
            if f.err < best8.f.err { best8 = (c0, c1, f) } else { break }
        }
        var result = pack(best8.a0, best8.a1, best8.f.index), bestErr = best8.f.err
        // 6-interpolant with explicit 0 and 255: helps blocks with fully transparent and fully opaque texels.
        let inner = v.filter { $0 != 0 && $0 != 255 }
        let il = inner.min() ?? 0, ih = inner.max() ?? 255
        let f6 = fit(il, ih)   // a0 <= a1 selects the 6-interpolant mode (exact 0 and 255 available)
        if f6.err < bestErr { result = pack(il, ih, f6.index); bestErr = f6.err }
        return result
    }

    private static func quantize565(_ c: (Double, Double, Double)) -> Int {
        let r = max(0, min(31, Int((c.0 * 31 / 255).rounded()))), g = max(0, min(63, Int((c.1 * 63 / 255).rounded()))), b = max(0, min(31, Int((c.2 * 31 / 255).rounded())))
        return r << 11 | g << 5 | b
    }

    /// One BC1 colour block (also the colour half of BC2/BC3). `punchThrough`: texels with alpha < 128 use the
    /// transparent index of the 3-colour mode (BC1 only). Colour error is weighted by luminance sensitivity and,
    /// for BC2/BC3, by alpha (fully transparent texels barely matter).
    static func encodeColor(_ b: [Int], punchThrough: Bool, alphaWeighted: Bool) -> [UInt8] {
        let transparent = (0..<16).map { punchThrough && b[$0 * 4 + 3] < 128 }
        let anyTransparent = transparent.contains(true)
        let weights = (0..<16).map { i -> Double in transparent[i] ? 0 : (alphaWeighted ? max(Double(b[i * 4 + 3]), 8) / 255 : 1) }
        let channelWeight = (0.30, 0.59, 0.11)
        func px(_ i: Int) -> (Double, Double, Double) { (Double(b[i * 4]), Double(b[i * 4 + 1]), Double(b[i * 4 + 2])) }

        func evaluate(_ c0in: Int, _ c1in: Int) -> (err: Double, bytes: [UInt8], index: [Int], c0: Int, c1: Int) {
            var c0 = c0in, c1 = c1in
            // 4-colour mode needs c0 > c1; 3-colour (transparent) mode needs c0 <= c1.
            if anyTransparent { if c0 > c1 { swap(&c0, &c1) } } else if c0 < c1 { swap(&c0, &c1) }
            let four = !anyTransparent && c0 > c1
            let pal = colorPalette(c0, c1, fourColor: four)
            let choices = four ? 4 : 3
            var err = 0.0, idx = [Int](repeating: 0, count: 16), packed: UInt32 = 0
            for i in 0..<16 {
                var k = 3
                if !transparent[i] {
                    let p = px(i); var bestD = Double.infinity
                    for j in 0..<choices {
                        let dr = Double(pal[j].0) - p.0, dg = Double(pal[j].1) - p.1, db = Double(pal[j].2) - p.2
                        let d = dr * dr * channelWeight.0 + dg * dg * channelWeight.1 + db * db * channelWeight.2
                        if d < bestD { bestD = d; k = j }
                    }
                    err += bestD * weights[i]
                }
                idx[i] = k; packed |= UInt32(k) << (2 * UInt32(i))
            }
            let bytes: [UInt8] = [UInt8(c0 & 255), UInt8(c0 >> 8), UInt8(c1 & 255), UInt8(c1 >> 8)] + (0..<4).map { UInt8(truncatingIfNeeded: packed >> (8 * UInt32($0))) }
            return (err, bytes, idx, c0, c1)
        }

        let opaque = (0..<16).filter { !transparent[$0] }
        if opaque.isEmpty { return evaluate(0, 0xFFFF).bytes }   // every texel transparent
        // Weighted mean and principal axis (power iteration on the covariance).
        var wsum = 0.0, mean = (0.0, 0.0, 0.0)
        for i in opaque { let p = px(i), w = weights[i] + 1e-6; wsum += w; mean.0 += p.0 * w; mean.1 += p.1 * w; mean.2 += p.2 * w }
        mean = (mean.0 / wsum, mean.1 / wsum, mean.2 / wsum)
        var cov = [Double](repeating: 0, count: 6)
        for i in opaque {
            let p = px(i), w = weights[i] + 1e-6, d = (p.0 - mean.0, p.1 - mean.1, p.2 - mean.2)
            cov[0] += w * d.0 * d.0; cov[1] += w * d.0 * d.1; cov[2] += w * d.0 * d.2
            cov[3] += w * d.1 * d.1; cov[4] += w * d.1 * d.2; cov[5] += w * d.2 * d.2
        }
        var axis = (1.0, 1.0, 1.0)
        for _ in 0..<8 {
            let n = (cov[0] * axis.0 + cov[1] * axis.1 + cov[2] * axis.2,
                     cov[1] * axis.0 + cov[3] * axis.1 + cov[4] * axis.2,
                     cov[2] * axis.0 + cov[4] * axis.1 + cov[5] * axis.2)
            let len = (n.0 * n.0 + n.1 * n.1 + n.2 * n.2).squareRoot()
            guard len > 1e-9 else { break }
            axis = (n.0 / len, n.1 / len, n.2 / len)
        }
        var lo = Double.infinity, hi = -Double.infinity
        for i in opaque { let p = px(i); let t = (p.0 - mean.0) * axis.0 + (p.1 - mean.1) * axis.1 + (p.2 - mean.2) * axis.2; lo = min(lo, t); hi = max(hi, t) }
        func at(_ t: Double) -> (Double, Double, Double) { (mean.0 + axis.0 * t, mean.1 + axis.1 * t, mean.2 + axis.2 * t) }
        var best = evaluate(quantize565(at(hi)), quantize565(at(lo)))
        // Bounding-box endpoints as an alternative start.
        var mn = (255.0, 255.0, 255.0), mx = (0.0, 0.0, 0.0)
        for i in opaque { let p = px(i); mn = (min(mn.0, p.0), min(mn.1, p.1), min(mn.2, p.2)); mx = (max(mx.0, p.0), max(mx.1, p.1), max(mx.2, p.2)) }
        let box = evaluate(quantize565(mx), quantize565(mn))
        if box.err < best.err { best = box }
        // Least-squares refinement of the two endpoints for the chosen indices.
        for _ in 0..<3 {
            let four = !anyTransparent && best.c0 > best.c1
            let wa: [Double] = four ? [1, 0, 2.0 / 3, 1.0 / 3] : [1, 0, 0.5, 0]
            var aa = 0.0, ab = 0.0, bb = 0.0, ax = (0.0, 0.0, 0.0), bx = (0.0, 0.0, 0.0)
            for i in opaque {
                let a = wa[best.index[i]], c = 1 - a, w = weights[i] + 1e-6, p = px(i)
                aa += w * a * a; ab += w * a * c; bb += w * c * c
                ax = (ax.0 + w * a * p.0, ax.1 + w * a * p.1, ax.2 + w * a * p.2)
                bx = (bx.0 + w * c * p.0, bx.1 + w * c * p.1, bx.2 + w * c * p.2)
            }
            let det = aa * bb - ab * ab
            guard abs(det) > 1e-9 else { break }
            let e0 = ((ax.0 * bb - bx.0 * ab) / det, (ax.1 * bb - bx.1 * ab) / det, (ax.2 * bb - bx.2 * ab) / det)
            let e1 = ((bx.0 * aa - ax.0 * ab) / det, (bx.1 * aa - ax.1 * ab) / det, (bx.2 * aa - ax.2 * ab) / det)
            let r = evaluate(quantize565(e0), quantize565(e1))
            if r.err < best.err - 1e-9 { best = r } else { break }
        }
        return best.bytes
    }

    // MARK: Quality

    /// PSNR in dB over the selected channels (RGB by default), alpha-weighted when `weightByAlpha`.
    static func psnr(_ a: RGBAImage, _ b: RGBAImage, channels: [Int] = [0, 1, 2], weightByAlpha: Bool = false) -> Double {
        guard a.width == b.width, a.height == b.height, a.pixels.count == b.pixels.count, !channels.isEmpty else { return 0 }
        var se = 0.0, n = 0.0
        for p in 0..<(a.width * a.height) {
            let w = weightByAlpha ? Double(a.pixels[p * 4 + 3]) / 255 : 1
            for c in channels { let d = Double(a.pixels[p * 4 + c]) - Double(b.pixels[p * 4 + c]); se += d * d * w }
            n += w * Double(channels.count)
        }
        guard n > 0 else { return 99 }
        let mse = se / n
        return mse <= 1e-12 ? 99 : 10 * log10(255 * 255 / mse)
    }
}

// MARK: - Filtering: resize, mip chains, alpha coverage, reconstruction

enum TextureFilter {
    // sRGB <-> linear tables.
    static let toLinear: [Float] = (0..<256).map { i in
        let c = Float(i) / 255
        return c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
    }
    static let toSRGB: [UInt8] = (0..<4096).map { i in
        let l = Float(i) / 4095
        let c = l <= 0.0031308 ? l * 12.92 : 1.055 * powf(l, 1 / 2.4) - 0.055
        return UInt8(max(0, min(255, (c * 255).rounded())))
    }

    /// Lanczos-3 weight.
    static func lanczos(_ x: Double) -> Double {
        let ax = abs(x)
        if ax < 1e-8 { return 1 }
        if ax >= 3 { return 0 }
        let px = Double.pi * ax
        return 3 * sin(px) * sin(px / 3) / (px * px)
    }

    /// Per output coordinate: first input index and normalised weights (clamped at the edges).
    static func contributions(input: Int, output: Int) -> [(start: Int, weights: [Float])] {
        let scale = Double(input) / Double(output), support = 3 * max(1, scale)
        return (0..<output).map { o in
            let center = (Double(o) + 0.5) * scale - 0.5
            let lo = Int((center - support).rounded(.up)), hi = Int((center + support).rounded(.down))
            var ws: [Double] = []
            for i in lo...max(lo, hi) { ws.append(lanczos((Double(i) - center) / max(1, scale))) }
            let total = ws.reduce(0, +)
            return (lo, ws.map { Float($0 / (abs(total) < 1e-12 ? 1 : total)) })
        }
    }

    /// Working channels per texel: premultiplied colour (3), alpha, straight colour (3), spare. The straight colour
    /// is what a texel ends up with when its filtered alpha is zero: premultiplication alone would turn fully
    /// transparent areas black, which destroys textures whose alpha is not opacity (packed masks, unused alpha).
    static let channels = 8

    private static func toWorking(_ img: RGBAImage, _ kind: TextureContentKind, row y: Int, into out: inout [Float]) {
        let w = img.width, C = channels
        img.pixels.withUnsafeBufferPointer { px in
            for x in 0..<w {
                let o = (y * w + x) * 4, a = Float(px[o + 3]) / 255, q = x * C
                switch kind {
                case .color, .data:
                    for c in 0..<3 {
                        let v = kind == .color ? toLinear[Int(px[o + c])] : Float(px[o + c]) / 255
                        out[q + c] = v * a; out[q + 4 + c] = v
                    }
                    out[q + 3] = a
                case .normal:
                    let nx = Float(px[o]) / 127.5 - 1, ny = Float(px[o + 1]) / 127.5 - 1
                    out[q] = nx; out[q + 1] = ny; out[q + 2] = max(0, 1 - nx * nx - ny * ny).squareRoot(); out[q + 3] = a
                    out[q + 4] = 0; out[q + 5] = 0; out[q + 6] = 0
                }
                out[q + 7] = 0
            }
        }
    }

    private static func fromWorking(_ v: [Float], _ kind: TextureContentKind, row y: Int, width w: Int, keepBlue: Bool, into px: inout [UInt8]) {
        let C = channels
        for x in 0..<w {
            let o = (y * w + x) * 4, q = x * C
            let a = max(0, min(1, v[q + 3]))
            switch kind {
            case .color, .data:
                // Below 1/510 the texel rounds to alpha 0: its colour comes from the straight average.
                let premul = a >= 1.0 / 510
                for c in 0..<3 {
                    let s = max(0, min(1, premul ? v[q + c] / a : v[q + 4 + c]))
                    px[o + c] = kind == .color ? toSRGB[Int((s * 4095).rounded())] : UInt8((s * 255).rounded())
                }
            case .normal:
                var nx = v[q], ny = v[q + 1], nz = v[q + 2]
                let len = (nx * nx + ny * ny + nz * nz).squareRoot()
                if len > 1e-6 { nx /= len; ny /= len; nz /= len } else { nx = 0; ny = 0; nz = 1 }
                px[o] = UInt8(max(0, min(255, ((nx + 1) * 127.5).rounded())))
                px[o + 1] = UInt8(max(0, min(255, ((ny + 1) * 127.5).rounded())))
                px[o + 2] = keepBlue ? UInt8(max(0, min(255, ((nz + 1) * 127.5).rounded()))) : 0
            }
            px[o + 3] = UInt8((a * 255).rounded())
        }
    }

    /// Integer reductions (2:1, 4:1 …, the only ones a mip chain uses) average k×k texels in the filtering space:
    /// against an area-sampled reference this scored higher than Lanczos-3 (synthetic decal, see the engine tests).
    /// Other ratios and enlargements use separable Lanczos-3. Rows are filtered on demand and only the rows the
    /// current output row needs are kept, so a 4096² texture never holds a full float copy in memory.
    static func resize(_ img: RGBAImage, width nw: Int, height nh: Int, kind: TextureContentKind, kernel: Kernel = .automatic) -> RGBAImage {
        guard nw > 0, nh > 0, img.width > 0, img.height > 0 else { return RGBAImage(width: max(0, nw), height: max(0, nh)) }
        if nw == img.width && nh == img.height { return img }
        if kernel != .lanczos, img.width % nw == 0, img.height % nh == 0, img.width / nw == img.height / nh, img.width / nw >= 2 {
            return areaReduce(img, factor: img.width / nw, kind: kind)
        }
        return lanczosResize(img, width: nw, height: nh, kind: kind)
    }
    enum Kernel { case automatic, lanczos }

    private static func blueUsed(_ img: RGBAImage) -> Bool { (0..<(img.width * img.height)).contains { img.pixels[$0 * 4 + 2] != 0 } }

    private static func areaReduce(_ img: RGBAImage, factor k: Int, kind: TextureContentKind) -> RGBAImage {
        let nw = img.width / k, nh = img.height / k, C = channels
        let keepBlue = kind == .normal && blueUsed(img)
        var out = RGBAImage(width: nw, height: nh)
        var src = [Float](repeating: 0, count: img.width * C), row = [Float](repeating: 0, count: nw * C)
        let scale = 1 / Float(k * k)
        for y in 0..<nh {
            for i in 0..<row.count { row[i] = 0 }
            for dy in 0..<k {
                toWorking(img, kind, row: y * k + dy, into: &src)
                for x in 0..<nw { for dx in 0..<k { let s = (x * k + dx) * C; for c in 0..<C { row[x * C + c] += src[s + c] } } }
            }
            for i in 0..<row.count { row[i] *= scale }
            fromWorking(row, kind, row: y, width: nw, keepBlue: keepBlue, into: &out.pixels)
        }
        return out
    }

    private static func lanczosResize(_ img: RGBAImage, width nw: Int, height nh: Int, kind: TextureContentKind) -> RGBAImage {
        let hc = contributions(input: img.width, output: nw), vc = contributions(input: img.height, output: nh), C = channels
        let keepBlue = kind == .normal && blueUsed(img)
        var cache: [Int: [Float]] = [:]
        var src = [Float](repeating: 0, count: img.width * C)
        func hrow(_ y: Int) -> [Float] {
            let yy = max(0, min(img.height - 1, y))
            if let r = cache[yy] { return r }
            toWorking(img, kind, row: yy, into: &src)
            var r = [Float](repeating: 0, count: nw * C)
            for x in 0..<nw {
                let c = hc[x]
                for (k, w) in c.weights.enumerated() {
                    let sx = max(0, min(img.width - 1, c.start + k)) * C
                    for ch in 0..<C { r[x * C + ch] += src[sx + ch] * w }
                }
            }
            cache[yy] = r
            return r
        }
        var out = RGBAImage(width: nw, height: nh)
        var row = [Float](repeating: 0, count: nw * C)
        for y in 0..<nh {
            let c = vc[y]
            for i in 0..<row.count { row[i] = 0 }
            for (k, w) in c.weights.enumerated() {
                let r = hrow(c.start + k)
                for i in 0..<row.count { row[i] += r[i] * w }
            }
            let lowest = max(0, min(img.height - 1, c.start))
            for key in cache.keys where key < lowest { cache[key] = nil }
            fromWorking(row, kind, row: y, width: nw, keepBlue: keepBlue, into: &out.pixels)
        }
        return out
    }

    /// True when most alpha values are near 0 or 255: alpha-tested (cut-out) content such as decal splats, foliage,
    /// fences. Filtering such alpha shrinks the visible area at lower mips; coverage preservation counters that.
    static func isCutout(_ img: RGBAImage) -> Bool {
        var edge = 0, total = 0
        for i in stride(from: 3, to: img.pixels.count, by: 4) { let a = img.pixels[i]; total += 1; if a <= 16 || a >= 239 { edge += 1 } }
        return total > 0 && img.hasNonOpaqueAlpha && Double(edge) / Double(total) >= 0.9
    }
    /// Fraction of texels with alpha at or above 128 (what an alpha test at 0.5 draws).
    static func coverage(_ img: RGBAImage) -> Double { 1 - img.transparentFraction }

    /// Scales alpha so the fraction of texels at or above 128 matches `target` (alpha-to-coverage preservation).
    static func preserveCoverage(_ img: inout RGBAImage, target: Double) {
        func cov(_ s: Double) -> Double {
            var n = 0
            for i in stride(from: 3, to: img.pixels.count, by: 4) where Double(img.pixels[i]) * s >= 127.5 { n += 1 }
            return Double(n) / Double(max(1, img.width * img.height))
        }
        var lo = 0.25, hi = 4.0
        for _ in 0..<20 { let mid = (lo + hi) / 2; if cov(mid) < target { lo = mid } else { hi = mid } }
        let s = (lo + hi) / 2
        guard abs(s - 1) > 0.01 else { return }
        for i in stride(from: 3, to: img.pixels.count, by: 4) { img.pixels[i] = UInt8(max(0, min(255, (Double(img.pixels[i]) * s).rounded()))) }
    }

    /// Full mip chain from the top level, each level filtered from the one above (Lanczos-3 at 2:1), with alpha
    /// coverage kept equal to the top level's for cut-out textures. Block-compressed levels below 4×4 are still
    /// produced (the encoder pads them), as the game's own chains do.
    static func mipChain(_ top: RGBAImage, levels: Int, kind: TextureContentKind) -> [RGBAImage] {
        var out = [top]
        let cutout = kind != .normal && isCutout(top), target = coverage(top)
        while out.count < levels {
            let p = out.last!
            guard p.width > 1 || p.height > 1 else { break }
            var next = resize(p, width: max(1, p.width / 2), height: max(1, p.height / 2), kind: kind)
            if cutout { preserveCoverage(&next, target: target) }
            out.append(next)
        }
        return out
    }

    /// Number of levels of a full chain down to 1×1.
    static func fullChainLevels(width: Int, height: Int) -> Int { Int(log2(Double(max(1, max(width, height))))) + 1 }

    // MARK: Reconstruction (classical, no machine-learning model)

    /// Smooths the seams of 4×4 block-compression artefacts: across each block boundary, a step smaller than
    /// `threshold` (and not part of a real edge, which is larger) is blended over the two texels either side.
    static func deblock(_ img: RGBAImage, threshold: Int = 12) -> RGBAImage {
        var out = img
        let w = img.width, h = img.height
        func blend(_ a: Int, _ b: Int) {
            for c in 0..<3 {
                let va = Int(img.pixels[a + c]), vb = Int(img.pixels[b + c])
                guard abs(va - vb) <= threshold else { continue }
                out.pixels[a + c] = UInt8((3 * va + vb + 2) / 4); out.pixels[b + c] = UInt8((va + 3 * vb + 2) / 4)
            }
        }
        for y in 0..<h { for x in stride(from: 4, to: w, by: 4) { blend((y * w + x - 1) * 4, (y * w + x) * 4) } }
        for y in stride(from: 4, to: h, by: 4) { for x in 0..<w { blend(((y - 1) * w + x) * 4, (y * w + x) * 4) } }
        return out
    }

    /// Unsharp mask on colour with halo clamping: the sharpened value never leaves the 3×3 neighbourhood's range,
    /// so edges get crisper without bright or dark rings. Alpha and normal maps are not sharpened.
    static func sharpen(_ img: RGBAImage, amount: Double = 0.6) -> RGBAImage {
        var out = img
        let w = img.width, h = img.height
        guard w >= 3, h >= 3 else { return img }
        for y in 0..<h {
            for x in 0..<w {
                let o = (y * w + x) * 4
                for c in 0..<3 {
                    var sum = 0, mn = 255, mx = 0
                    for dy in -1...1 { for dx in -1...1 {
                        let v = Int(img.pixels[(max(0, min(h - 1, y + dy)) * w + max(0, min(w - 1, x + dx))) * 4 + c])
                        sum += v; mn = min(mn, v); mx = max(mx, v)
                    } }
                    let v = Double(img.pixels[o + c]), blur = Double(sum) / 9
                    out.pixels[o + c] = UInt8(max(Double(mn), min(Double(mx), (v + amount * (v - blur)).rounded())))
                }
            }
        }
        return out
    }

    /// Reconstruction for display at a larger size: block-artefact smoothing, Lanczos-3 enlargement in linear light,
    /// halo-free sharpening. Enlargement RAISES graphics memory by factor² — it is never used to save memory.
    static func reconstruct(_ img: RGBAImage, factor: Int, kind: TextureContentKind, fromBlockCompressed: Bool) -> RGBAImage {
        let base = fromBlockCompressed && kind != .normal ? deblock(img) : img
        let up = resize(base, width: img.width * max(1, factor), height: img.height * max(1, factor), kind: kind)
        return kind == .normal ? up : sharpen(up)
    }
}

// MARK: - Texture role (what the texture is for decides how it may be filtered)

extension YTDTexture {
    var contentKind: TextureContentKind {
        // Only BC5 normals are unpacked and renormalised: the X/Y layout of other formats (DXT5 "nm" swizzles)
        // isn't known for a given texture, so those are filtered as stored data instead of being guessed.
        if isLikelyNormalMap { return format == TextureCodec.bc5 ? .normal : .data }
        if isLikelySpecularMap { return .data }
        let n = name.lowercased()
        if format == TextureCodec.bc4 || ["_mask", "_height", "_ao", "_rough", "_metal"].contains(where: { n.hasSuffix($0) || n.contains($0 + "_") }) { return .data }
        return .color
    }
}

/// Re-encodes one texture level through decode → filter → encode, and checks the result decodes close to the
/// filtered reference (encoder error) and keeps its transparency.
enum TextureReencoder {
    struct Level { let data: Data; let width: Int; let height: Int; let psnr: Double }
    struct Output { var levels: [Level]; var transparentBefore: Double; var transparentAfter: Double; var minPSNR: Double { levels.map(\.psnr).min() ?? 0 } }

    /// `top`: the stored top level. Produces `mips` levels at `width`×`height` and below, in `format`.
    static func rebuild(top data: Data, format: UInt32, width: Int, height: Int, newWidth: Int, newHeight: Int, mips: Int,
                        kind: TextureContentKind, minPSNR: Double = 20) -> Output? {
        guard TextureCodec.canCode(format), let src = TextureCodec.decode(data, format: format, width: width, height: height) else { return nil }
        var top = TextureFilter.resize(src, width: newWidth, height: newHeight, kind: kind)
        let cutout = kind != .normal && TextureFilter.isCutout(src)
        if cutout { TextureFilter.preserveCoverage(&top, target: TextureFilter.coverage(src)) }
        let chain = TextureFilter.mipChain(top, levels: mips, kind: kind)
        guard chain.count == mips else { return nil }
        var levels: [Level] = []
        for img in chain {
            guard let enc = TextureCodec.encode(img, format: format), let back = TextureCodec.decode(enc, format: format, width: img.width, height: img.height) else { return nil }
            let channels: [Int] = format == TextureCodec.bc4 || format == 28 ? (format == 28 ? [3] : [0]) : format == TextureCodec.bc5 ? [0, 1] : [0, 1, 2]
            let p = TextureCodec.psnr(img, back, channels: channels, weightByAlpha: TextureFormatInfo.hasAlpha(format) && format != 28)
            // A gross-failure gate, not a quality target: small levels (< 32 px) of busy content legitimately score low.
            if max(img.width, img.height) >= 32, p < minPSNR { return nil }
            levels.append(Level(data: enc, width: img.width, height: img.height, psnr: p))
        }
        let after = TextureCodec.decode(levels[0].data, format: format, width: newWidth, height: newHeight)?.transparentFraction ?? 0
        return Output(levels: levels, transparentBefore: src.transparentFraction, transparentAfter: after)
    }
}

// MARK: - Reconstruction export (enlarged copies for editing or for a stronger device)

enum TextureReconstruction {
    struct Report {
        let name: String, format: String
        let fromWidth: Int, fromHeight: Int, toWidth: Int, toHeight: Int, mips: Int
        let bytesBefore: Int, bytesAfter: Int
        var line: String {
            "\(name): \(fromWidth)×\(fromHeight) → \(toWidth)×\(toHeight) \(format), \(mips) mip(s); texture memory \(GraphicsBudget.mb(bytesBefore)) → \(GraphicsBudget.mb(bytesAfter)) (larger: enlarging never saves memory)"
        }
    }

    /// Decodes the top level, reconstructs it at `factor`× (deblock, Lanczos-3, halo-free sharpening), builds a full
    /// mip chain and encodes it in the texture's own format, wrapped as a DDS. nil when the format has no encoder.
    static func enlargedDDS(_ t: YTDTexture, factor: Int) -> (dds: Data, report: Report)? {
        guard factor >= 2, factor <= 4, t.depth <= 1, TextureCodec.canCode(t.format),
              let top = TextureCodec.decode(t.data, format: t.format, width: t.width, height: t.height) else { return nil }
        let block = TextureFormatInfo.layout(t.format)?.blockCompressed == true
        let kind = t.contentKind
        var up = TextureFilter.reconstruct(top, factor: factor, kind: kind, fromBlockCompressed: block)
        if kind != .normal && TextureFilter.isCutout(top) { TextureFilter.preserveCoverage(&up, target: TextureFilter.coverage(top)) }
        var levels = 1, w = up.width, h = up.height
        while min(w / 2, h / 2) >= (block ? 4 : 1) { w /= 2; h /= 2; levels += 1 }
        var data = Data()
        for img in TextureFilter.mipChain(up, levels: levels, kind: kind) {
            guard let e = TextureCodec.encode(img, format: t.format) else { return nil }
            data.append(e)
        }
        guard let dds = DDSExporter.file(format: t.format, width: up.width, height: up.height, mips: levels, data: data) else { return nil }
        return (dds, Report(name: t.name, format: t.formatName, fromWidth: t.width, fromHeight: t.height, toWidth: up.width, toHeight: up.height,
                            mips: levels, bytesBefore: t.data.count, bytesAfter: data.count))
    }
}
