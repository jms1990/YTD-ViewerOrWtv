import Foundation
import UIKit

/// Bounded DDS reader for legacy DDS headers and BC1/BC2/BC3 plus 32-bit RGBA/BGRA.
/// This decodes pixel data only; it does not claim GTA RSC7/YTD serialization support.
enum TextureDDSDecoder {
    struct Result {
        let image: UIImage
        let width: Int
        let height: Int
        let format: String
        let mipCount: Int
    }

    enum DecodeError: LocalizedError {
        case invalidHeader, unsupportedFormat(String), invalidDimensions, truncatedData
        var errorDescription: String? {
            switch self {
            case .invalidHeader: return "The DDS header is invalid or incomplete."
            case .unsupportedFormat(let value): return "DDS pixel format is not supported: \(value)."
            case .invalidDimensions: return "DDS dimensions are invalid or exceed safe preview limits."
            case .truncatedData: return "The DDS pixel payload is truncated."
            }
        }
    }

    static func decode(_ data: Data) throws -> Result {
        let b = [UInt8](data)
        guard b.count >= 128, Array(b[0..<4]) == Array("DDS ".utf8), u32(b, 4) == 124 else { throw DecodeError.invalidHeader }
        let height = Int(u32(b, 12)), width = Int(u32(b, 16))
        guard width > 0, height > 0, width <= 16384, height <= 16384, width * height <= 64_000_000 else { throw DecodeError.invalidDimensions }
        let mipCount = max(1, Int(u32(b, 28)))
        let pfFlags = u32(b, 80), fourCC = String(bytes: b[84..<88], encoding: .ascii) ?? ""
        let rgbBits = u32(b, 88), rMask = u32(b, 92), gMask = u32(b, 96), bMask = u32(b, 100), aMask = u32(b, 104)
        let format: String
        let pixels: [UInt8]
        if (pfFlags & 0x4) != 0 {
            switch fourCC {
            case "DXT1": format = "BC1 / DXT1"; pixels = try decodeBC(data: b, offset: 128, width: width, height: height, mode: .bc1)
            case "DXT3": format = "BC2 / DXT3"; pixels = try decodeBC(data: b, offset: 128, width: width, height: height, mode: .bc2)
            case "DXT5": format = "BC3 / DXT5"; pixels = try decodeBC(data: b, offset: 128, width: width, height: height, mode: .bc3)
            case "ATI1", "BC4U": format = "BC4 / ATI1 UNORM"; pixels = try decodeBC(data: b, offset: 128, width: width, height: height, mode: .bc4)
            case "ATI2", "BC5U": format = "BC5 / ATI2 UNORM"; pixels = try decodeBC(data: b, offset: 128, width: width, height: height, mode: .bc5)
            default: throw DecodeError.unsupportedFormat(fourCC)
            }
        } else if (pfFlags & 0x40) != 0, rgbBits == 32 {
            format = "32-bit RGB(A)"
            let required = width * height * 4
            guard b.count >= 128 + required else { throw DecodeError.truncatedData }
            var out = [UInt8](repeating: 255, count: required)
            for i in 0..<(width * height) {
                let p = 128 + i * 4
                out[i*4] = channel(b[p..<p+4], mask: rMask)
                out[i*4+1] = channel(b[p..<p+4], mask: gMask)
                out[i*4+2] = channel(b[p..<p+4], mask: bMask)
                out[i*4+3] = aMask == 0 ? 255 : channel(b[p..<p+4], mask: aMask)
            }
            pixels = out
        } else { throw DecodeError.unsupportedFormat("pixel flags \(pfFlags), bits \(rgbBits)") }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cg = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                               space: colorSpace, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue),
                               provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { throw DecodeError.invalidHeader }
        return Result(image: UIImage(cgImage: cg), width: width, height: height, format: format, mipCount: mipCount)
    }

    private enum Mode: Equatable { case bc1, bc2, bc3, bc4, bc5 }
    private static func decodeBC(data: [UInt8], offset: Int, width: Int, height: Int, mode: Mode) throws -> [UInt8] {
        let blockBytes = (mode == .bc1 || mode == .bc4) ? 8 : 16
        let blocksX = (width + 3) / 4, blocksY = (height + 3) / 4
        let required = offset + blocksX * blocksY * blockBytes
        guard data.count >= required else { throw DecodeError.truncatedData }
        var out = [UInt8](repeating: 0, count: width * height * 4)
        var cursor = offset
        for by in 0..<blocksY { for bx in 0..<blocksX {
            if mode == .bc4 || mode == .bc5 {
                let red = decodeAlphaBlock(data, cursor)
                let green = mode == .bc5 ? decodeAlphaBlock(data, cursor + 8) : red
                cursor += mode == .bc5 ? 16 : 8
                for py in 0..<4 { for px in 0..<4 {
                    let x = bx*4+px, y = by*4+py; if x >= width || y >= height { continue }
                    let i = py*4+px, dest = (y*width+x)*4
                    out[dest] = red[i]
                    out[dest+1] = mode == .bc5 ? green[i] : red[i]
                    out[dest+2] = mode == .bc5 ? 128 : red[i]
                    out[dest+3] = 255
                } }
                continue
            }
            var alpha = [UInt8](repeating: 255, count: 16)
            if mode == .bc2 {
                for i in 0..<8 { let v = data[cursor+i]; alpha[i*2] = (v & 0x0F) * 17; alpha[i*2+1] = (v >> 4) * 17 }
                cursor += 8
            } else if mode == .bc3 {
                alpha = decodeAlphaBlock(data, cursor)
                cursor += 8
            }
            let c0 = UInt16(data[cursor]) | UInt16(data[cursor+1]) << 8
            let c1 = UInt16(data[cursor+2]) | UInt16(data[cursor+3]) << 8
            let colors = colorTable(c0, c1, allowTransparent: mode == .bc1)
            let indices = UInt32(data[cursor+4]) | UInt32(data[cursor+5]) << 8 | UInt32(data[cursor+6]) << 16 | UInt32(data[cursor+7]) << 24
            cursor += 8
            for py in 0..<4 { for px in 0..<4 {
                let x = bx*4+px, y = by*4+py; if x >= width || y >= height { continue }
                let i = py*4+px, ci = Int((indices >> (2*i)) & 3), color = colors[ci], dest = (y*width+x)*4
                out[dest] = color.0; out[dest+1] = color.1; out[dest+2] = color.2
                out[dest+3] = mode == .bc1 && ci == 3 && c0 <= c1 ? 0 : alpha[i]
            } }
        } }
        return out
    }

    private static func decodeAlphaBlock(_ data: [UInt8], _ offset: Int) -> [UInt8] {
        let a0 = Int(data[offset]), a1 = Int(data[offset+1])
        var table = [UInt8](repeating: 0, count: 8)
        table[0] = UInt8(a0); table[1] = UInt8(a1)
        if a0 > a1 {
            for i in 1...6 { table[i+1] = UInt8(((7-i)*a0 + i*a1)/7) }
        } else {
            for i in 1...4 { table[i+1] = UInt8(((5-i)*a0 + i*a1)/5) }
            table[6] = 0; table[7] = 255
        }
        var bits: UInt64 = 0
        for i in 0..<6 { bits |= UInt64(data[offset+2+i]) << (8*i) }
        return (0..<16).map { table[Int((bits >> (3*$0)) & 7)] }
    }

    private static func colorTable(_ a: UInt16, _ b: UInt16, allowTransparent: Bool) -> [(UInt8,UInt8,UInt8)] {
        func rgb(_ c: UInt16) -> (Int,Int,Int) { (Int((c >> 11) & 31)*255/31, Int((c >> 5) & 63)*255/63, Int(c & 31)*255/31) }
        let x = rgb(a), y = rgb(b)
        let c0 = (UInt8(x.0),UInt8(x.1),UInt8(x.2)), c1 = (UInt8(y.0),UInt8(y.1),UInt8(y.2))
        let c2 = (UInt8((2*x.0+y.0)/3),UInt8((2*x.1+y.1)/3),UInt8((2*x.2+y.2)/3))
        if allowTransparent && a <= b { return [c0,c1,(UInt8((x.0+y.0)/2),UInt8((x.1+y.1)/2),UInt8((x.2+y.2)/2)),(0,0,0)] }
        let c3 = (UInt8((x.0+2*y.0)/3),UInt8((x.1+2*y.1)/3),UInt8((x.2+2*y.2)/3))
        return [c0,c1,c2,c3]
    }
    private static func channel<C: Collection>(_ bytes: C, mask: UInt32) -> UInt8 where C.Element == UInt8 {
        guard mask != 0 else { return 255 }
        let shift = mask.trailingZeroBitCount, maxValue = mask >> shift
        let raw = bytes.enumerated().reduce(UInt32(0)) { $0 | (UInt32($1.element) << (8*$1.offset)) }
        let scaled = UInt64((raw & mask) >> shift)
        let maximum = UInt64(maxValue)
        let numerator = scaled * 255 + maximum / 2
        let denominator = max(UInt64(1), maximum)
        let normalized = numerator / denominator
        return UInt8(min(UInt64(255), normalized))
    }
    private static func u32(_ b: [UInt8], _ o: Int) -> UInt32 { UInt32(b[o]) | UInt32(b[o+1]) << 8 | UInt32(b[o+2]) << 16 | UInt32(b[o+3]) << 24 }
}
