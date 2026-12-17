import Foundation

enum BlockResampler {
    /// Halves an uncompressed image with a 2×2 box filter applied to each byte channel independently
    /// (valid for 8-bit-per-channel formats such as A8R8G8B8, A8L8, L8, A8). Width and height must be even.
    static func halveUncompressed(_ data: Data, width: Int, height: Int, bytesPerPixel bpp: Int) -> Data {
        let w = width / 2, h = height / 2
        var out = [UInt8](repeating: 0, count: w * h * bpp)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let src = raw.bindMemory(to: UInt8.self)
            let row = width * bpp
            for y in 0..<h {
                for x in 0..<w {
                    let a = (2 * y) * row + (2 * x) * bpp, o = (y * w + x) * bpp
                    for c in 0..<bpp {
                        let sum = Int(src[a + c]) + Int(src[a + bpp + c]) + Int(src[a + row + c]) + Int(src[a + row + bpp + c])
                        out[o + c] = UInt8((sum + 2) / 4)
                    }
                }
            }
        }
        return Data(out)
    }

    /// Halves BC4 (channels: 1) or BC5 (channels: 2). Each channel is an independent 8-byte block.
    static func halveChannels(_ data: Data, width: Int, height: Int, channels: Int) -> Data {
        let src = [UInt8](data), w = width / 2, h = height / 2
        func table(_ a: Int, _ b: Int) -> [Int] {
            a > b ? [a, b] + (1...6).map { ((7 - $0) * a + $0 * b) / 7 }
                  : [a, b] + (1...4).map { ((5 - $0) * a + $0 * b) / 5 } + [0, 255]
        }
        var planes = [[Int]](repeating: [Int](repeating: 0, count: width * height), count: channels)
        for c in 0..<channels {
            for by in 0..<height / 4 {
                for bx in 0..<width / 4 {
                    let p = (by * (width / 4) + bx) * channels * 8 + c * 8
                    let values = table(Int(src[p]), Int(src[p + 1]))
                    let index = (0..<6).reduce(0) { $0 | Int(src[p + 2 + $1]) << (8 * $1) }
                    for i in 0..<16 { planes[c][(by * 4 + i / 4) * width + bx * 4 + i % 4] = values[(index >> (3 * i)) & 7] }
                }
            }
        }
        var out = [UInt8]()
        for by in 0..<h / 4 {
            for bx in 0..<w / 4 {
                for c in 0..<channels {
                    let block: [Int] = (0..<16).map { i in
                        let o = (by * 4 + i / 4) * 2 * width + (bx * 4 + i % 4) * 2
                        return (planes[c][o] + planes[c][o + 1] + planes[c][o + width] + planes[c][o + width + 1] + 2) / 4
                    }
                    let hi = block.max()!, lo = block.min()!, values = table(hi, lo)
                    var index = 0
                    if hi > lo { for i in 0..<16 { index |= (0..<8).min { abs(values[$0] - block[i]) < abs(values[$1] - block[i]) }! << (3 * i) } }
                    out += [UInt8(hi), UInt8(lo)] + (0..<6).map { UInt8(truncatingIfNeeded: index >> (8 * $0)) }
                }
            }
        }
        return Data(out)
    }

    static func halve(_ data: Data, width: Int, height: Int, bc3: Bool) -> Data {
        let src = [UInt8](data), size = bc3 ? 16 : 8
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        func rgb(_ c: Int) -> [Int] { [(c >> 11) * 255 / 31, ((c >> 5) & 63) * 255 / 63, (c & 31) * 255 / 31, 255] }
        func mix(_ a: [Int], _ b: [Int], _ x: Int, _ y: Int) -> [Int] { [0, 1, 2, 3].map { (a[$0] * x + b[$0] * y) / (x + y) } }
        func colors(_ c0: Int, _ c1: Int, _ four: Bool) -> [[Int]] {
            let a = rgb(c0), b = rgb(c1)
            return four ? [a, b, mix(a, b, 2, 1), mix(a, b, 1, 2)] : [a, b, mix(a, b, 1, 1), [0, 0, 0, 0]]
        }
        func alphas(_ a: Int, _ b: Int) -> [Int] {
            a > b ? [a, b] + (1...6).map { ((7 - $0) * a + $0 * b) / 7 }
                  : [a, b] + (1...4).map { ((5 - $0) * a + $0 * b) / 5 } + [0, 255]
        }
        func bits(_ from: Int, _ count: Int) -> Int { (0..<count).reduce(0) { $0 | Int(src[from + $1]) << (8 * $1) } }
        for by in 0..<height / 4 {
            for bx in 0..<width / 4 {
                let p = (by * (width / 4) + bx) * size, c = p + size - 8
                let c0 = bits(c, 2), c1 = bits(c + 2, 2), index = bits(c + 4, 4)
                let palette = colors(c0, c1, bc3 || c0 > c1)
                let alpha = bc3 ? alphas(Int(src[p]), Int(src[p + 1])) : []
                let alphaIndex = bc3 ? bits(p + 2, 6) : 0
                for i in 0..<16 {
                    var v = palette[(index >> (2 * i)) & 3]
                    if bc3 { v[3] = alpha[(alphaIndex >> (3 * i)) & 7] }
                    let o = ((by * 4 + i / 4) * width + bx * 4 + i % 4) * 4
                    for n in 0..<4 { rgba[o + n] = UInt8(v[n]) }
                }
            }
        }
        let w = width / 2, h = height / 2
        var out = [UInt8]()
        out.reserveCapacity(w / 4 * h / 4 * size)
        func put(_ value: Int, _ count: Int) { for i in 0..<count { out.append(UInt8(truncatingIfNeeded: value >> (8 * i))) } }
        func distance(_ a: [Int], _ b: [Int]) -> Int {
            var total = 0
            for i in 0..<3 { let d: Int = a[i] - b[i]; total += d * d }
            return total
        }
        func pack(_ v: [Int]) -> Int { (v[0] >> 3) << 11 | (v[1] >> 2) << 5 | v[2] >> 3 }
        for by in 0..<h / 4 {
            for bx in 0..<w / 4 {
                let block: [[Int]] = (0..<16).map { i in
                    let x = (bx * 4 + i % 4) * 2, y = (by * 4 + i / 4) * 2
                    let four = [(0, 0), (1, 0), (0, 1), (1, 1)].map { ((y + $0.1) * width + x + $0.0) * 4 }
                    // Weight colour by alpha so transparent pixels don't darken edges.
                    let weight = four.reduce(0) { $0 + Int(rgba[$1 + 3]) + 1 }
                    var v = [0, 1, 2].map { n in four.reduce(0) { $0 + Int(rgba[$1 + n]) * (Int(rgba[$1 + 3]) + 1) } / weight }
                    v.append(four.reduce(0) { $0 + Int(rgba[$1 + 3]) } / 4)
                    return v
                }
                if bc3 {
                    let a = block.map { $0[3] }, hi = a.max()!, lo = a.min()!
                    let table = alphas(hi, lo)
                    var index = 0
                    if hi > lo { for i in 0..<16 { index |= (0..<8).min { abs(table[$0] - a[i]) < abs(table[$1] - a[i]) }! << (3 * i) } }
                    put(hi, 1); put(lo, 1); put(index, 6)
                }
                let clear = !bc3 && block.contains { $0[3] < 128 }
                let solid = block.filter { bc3 || $0[3] >= 128 }
                var ends = (solid.first ?? [0, 0, 0, 255], solid.first ?? [0, 0, 0, 255])
                for a in solid { for b in solid where distance(a, b) > distance(ends.0, ends.1) { ends = (a, b) } }
                var c0 = pack(ends.0), c1 = pack(ends.1)
                if clear ? c0 > c1 : c0 < c1 { swap(&c0, &c1) }
                let palette = colors(c0, c1, bc3 || c0 > c1)
                let choices = bc3 || c0 > c1 ? 4 : 3
                var index = 0
                for i in 0..<16 {
                    let pick = clear && block[i][3] < 128 ? 3 : (0..<choices).min { distance(palette[$0], block[i]) < distance(palette[$1], block[i]) }!
                    index |= pick << (2 * i)
                }
                put(c0, 2); put(c1, 2); put(index, 4)
            }
        }
        return Data(out)
    }
}
