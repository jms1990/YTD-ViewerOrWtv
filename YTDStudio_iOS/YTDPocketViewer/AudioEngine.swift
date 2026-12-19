import Foundation

// Audio inspection: WAV (RIFF), Ogg (Vorbis/Opus), MP3 frame headers, GTA V AWC containers and REL
// headers. Read-only analysis plus PCM WAV export of uncompressed AWC streams.
//
// Evidence: WAV/Ogg/MP3 follow their published specifications and are tested on generated files.
// AWC: header/stream/chunk table layout follows the public CodeWalker reader; no real AWC was
// available to verify it, so every table is bounds-checked against the file and anything that fails
// is reported as "not recognised / possibly encrypted" instead of being interpreted. REL: only the
// leading type and data-length fields are read; REL files are never modified.

struct AudioReport {
    var format: String
    var facts: [(String, String)] = []
    var warnings: [String] = []
    var streams: [AWCStream] = []
    var durationSeconds: Double?
    var sampleRate: Int?
    var channels: Int?
    var bitrate: Int?
}

struct AWCStream: Identifiable {
    let id: UInt32
    var chunks: [(type: UInt8, offset: Int, size: Int)]
    var sampleRate: Int?
    var samples: Int?
    var codec: UInt8?
    var codecName: String {
        guard let c = codec else { return "unknown" }
        switch c { case 0: return "PCM 16-bit"; case 4: return "IMA ADPCM"; default: return String(format: "codec 0x%02X", c) }
    }
    static func chunkName(_ t: UInt8) -> String {
        switch t {
        case 0x55: return "data"; case 0xFA: return "format"; case 0x48: return "streamformat"; case 0xA3: return "seektable"
        case 0xBD: return "markers"; case 0x36: return "peak"; case 0x5C: return "animation"; case 0x2B: return "gesture"
        default: return String(format: "0x%02X", t)
        }
    }
}

enum AudioEngine {
    static func inspect(name: String, data d: Data) -> AudioReport {
        let ext = (name as NSString).pathExtension.lowercased()
        if d.count >= 12, d.prefix(4) == Data("RIFF".utf8), d.subdata(in: 8..<12) == Data("WAVE".utf8) { return wav(d) }
        if d.prefix(4) == Data("OggS".utf8) { return ogg(d) }
        if ext == "awc" { return awc(d) }
        if ext == "rel" { return rel(d) }
        if ext == "mp3" || d.prefix(3) == Data("ID3".utf8) { return mp3(d) }
        return AudioReport(format: "Unknown audio", warnings: ["Not a recognised audio container."])
    }

    static func wav(_ d: Data) -> AudioReport {
        var r = AudioReport(format: "WAV (RIFF)")
        var o = 12, fmt: (tag: UInt16, ch: Int, rate: Int, bits: Int, align: Int)? = nil, dataBytes = 0
        while o + 8 <= d.count {
            guard let size = try? d.u32(o + 4) else { break }
            let id = String(bytes: d.subdata(in: o..<(o + 4)), encoding: .ascii) ?? "????"
            if id == "fmt ", o + 24 <= d.count, let tag = try? d.u16(o + 8), let ch = try? d.u16(o + 10), let rate = try? d.u32(o + 12),
               let align = try? d.u16(o + 20), let bits = try? d.u16(o + 22) {
                fmt = (tag, Int(ch), Int(rate), Int(bits), Int(align))
            } else if id == "data" { dataBytes = min(Int(size), d.count - o - 8) }
            o += 8 + Int(size) + Int(size & 1)
        }
        guard let f = fmt else { r.warnings.append("No fmt chunk."); return r }
        r.sampleRate = f.rate; r.channels = f.ch
        let codec = f.tag == 1 ? "PCM" : f.tag == 3 ? "IEEE float" : f.tag == 0xFFFE ? "extensible" : String(format: "tag 0x%04X", f.tag)
        r.facts = [("Codec", codec), ("Channels", "\(f.ch)"), ("Sample rate", "\(f.rate) Hz"), ("Bits", "\(f.bits)")]
        if f.align > 0, f.rate > 0 { r.durationSeconds = Double(dataBytes / f.align) / Double(f.rate) }
        r.bitrate = f.rate * f.ch * f.bits
        if f.rate > 48_000 { r.warnings.append("Sample rate above 48 kHz: GTA V mixes at 48 kHz or lower, so this only costs space.") }
        return r
    }

    static func ogg(_ d: Data) -> AudioReport {
        var r = AudioReport(format: "Ogg")
        guard d.count >= 27 else { r.warnings.append("Truncated Ogg page."); return r }
        let segs = Int(d[26]); let body = 27 + segs
        guard body + 19 <= d.count else { r.warnings.append("Truncated Ogg header."); return r }
        let p = d.subdata(in: body..<min(d.count, body + 64))
        if p.count >= 30, p[0] == 1, p.subdata(in: 1..<7) == Data("vorbis".utf8) {
            r.format = "Ogg Vorbis"
            r.channels = Int(p[11]); r.sampleRate = Int((try? p.u32(12)) ?? 0)
            r.bitrate = Int(Int32(bitPattern: (try? p.u32(20)) ?? 0))
        } else if p.count >= 19, p.prefix(8) == Data("OpusHead".utf8) {
            r.format = "Ogg Opus"; r.channels = Int(p[9]); r.sampleRate = Int((try? p.u32(12)) ?? 0)
        } else { r.warnings.append("Unknown Ogg codec.") }
        // Duration: granule position of the last page / sample rate (Opus granules run at 48 kHz).
        var last = -1, i = d.count - 27
        while i >= 0 { if d[i] == 0x4F, d[i + 1] == 0x67, d[i + 2] == 0x67, d[i + 3] == 0x53 { last = i; break }; i -= 1 }
        if last >= 0, let g = try? d.u64(last + 6), g != UInt64.max {
            let rate = r.format == "Ogg Opus" ? 48_000 : (r.sampleRate ?? 0)
            if rate > 0 { r.durationSeconds = Double(g) / Double(rate) }
        }
        r.facts = [("Codec", r.format), ("Channels", "\(r.channels ?? 0)"), ("Sample rate", "\(r.sampleRate ?? 0) Hz")]
        if let b = r.bitrate, b > 0 { r.facts.append(("Nominal bitrate", "\(b / 1000) kbps")) }
        return r
    }

    static func mp3(_ d: Data) -> AudioReport {
        var r = AudioReport(format: "MP3")
        var o = 0
        if d.count >= 10, d.prefix(3) == Data("ID3".utf8) {
            o = 10 + (Int(d[6] & 0x7F) << 21 | Int(d[7] & 0x7F) << 14 | Int(d[8] & 0x7F) << 7 | Int(d[9] & 0x7F))
        }
        while o + 4 <= d.count, !(d[o] == 0xFF && d[o + 1] & 0xE0 == 0xE0) { o += 1; if o > 1 << 20 { break } }
        guard o + 4 <= d.count else { r.warnings.append("No MPEG frame header found."); return r }
        let b1 = d[o + 1], b2 = d[o + 2], b3 = d[o + 3]
        let version = (b1 >> 3) & 3, layer = (b1 >> 1) & 3, brIdx = Int(b2 >> 4), srIdx = Int((b2 >> 2) & 3)
        let rates: [UInt8: [Int]] = [3: [44100, 48000, 32000], 2: [22050, 24000, 16000], 0: [11025, 12000, 8000]]
        let l3v1 = [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320, 0]
        let l3v2 = [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160, 0]
        guard layer == 1, srIdx < 3, let sr = rates[version]?[srIdx] else { r.warnings.append("Not an MPEG Layer III stream."); return r }
        let kbps = version == 3 ? l3v1[brIdx] : l3v2[brIdx]
        r.sampleRate = sr; r.channels = (b3 >> 6) == 3 ? 1 : 2; r.bitrate = kbps * 1000
        if kbps > 0 { r.durationSeconds = Double(d.count - o) * 8 / Double(kbps * 1000) }
        r.facts = [("Codec", "MPEG Layer III"), ("Sample rate", "\(sr) Hz"), ("Channels", "\(r.channels!)"), ("Bitrate (first frame)", "\(kbps) kbps")]
        r.warnings.append("GTA V does not play MP3 directly; it must be converted into an AWC by an audio tool.")
        return r
    }

    static func rel(_ d: Data) -> AudioReport {
        var r = AudioReport(format: "Audio REL (game audio configuration)")
        guard d.count >= 8, let type = try? d.u32(0), let len = try? d.u32(4) else { r.warnings.append("Too short."); return r }
        r.facts = [("Type field", "\(type)"), ("Data length field", "\(len)"), ("File size", "\(d.count)")]
        if Int(len) + 8 > d.count { r.warnings.append("Declared data length exceeds the file: damaged or not a REL.") }
        r.warnings.append("REL files hold hashed references to sounds; they are preserved byte-for-byte and never rewritten.")
        return r
    }

    static func awc(_ d: Data) -> AudioReport {
        var r = AudioReport(format: "GTA V AWC audio container")
        guard d.count >= 16, let magic = try? d.u32(0) else { r.warnings.append("Too short to be an AWC."); return r }
        guard magic == 0x5441_4441 || magic == 0x4144_4154 else {
            r.warnings.append("No ADAT signature: the AWC is encrypted (as in the base game) or not an AWC. It is preserved unchanged.")
            return r
        }
        let bigEndian = magic == 0x4144_4154
        func u16(_ o: Int) -> Int? { guard let v = try? d.u16(o) else { return nil }; return Int(bigEndian ? v.byteSwapped : v) }
        func u32(_ o: Int) -> UInt32? { guard let v = try? d.u32(o) else { return nil }; return bigEndian ? v.byteSwapped : v }
        func u64(_ o: Int) -> UInt64? { guard let v = try? d.u64(o) else { return nil }; return bigEndian ? v.byteSwapped : v }
        guard let version = u16(4), let flags = u16(6), let count32 = u32(8), let dataOffset = u32(12) else { return r }
        let count = Int(count32)
        r.facts = [("Byte order", bigEndian ? "big-endian (console)" : "little-endian (PC)"), ("Version", "\(version)"),
                   ("Flags", String(format: "0x%04X", flags)), ("Streams", "\(count)"), ("Data offset", "\(dataOffset)")]
        guard count > 0, count <= 4096, Int(dataOffset) <= d.count else { r.warnings.append("Stream table is out of range: not interpreted."); return r }
        var o = 16
        if flags & 1 != 0 { o += 2 * count }
        var streams: [AWCStream] = []
        for i in 0..<count {
            guard let v = u32(o + i * 4) else { r.warnings.append("Truncated stream table."); return r }
            streams.append(AWCStream(id: v & 0x1FFF_FFFF, chunks: Array(repeating: (0, 0, 0), count: Int(v >> 29))))
        }
        o += 4 * count
        for s in streams.indices {
            for c in streams[s].chunks.indices {
                guard let v = u64(o) else { r.warnings.append("Truncated chunk table."); return r }
                let type = UInt8(v >> 56), size = Int((v >> 28) & 0x0FFF_FFFF), off = Int(v & 0x0FFF_FFFF)
                guard off + size <= d.count else {
                    r.warnings.append("Chunk \(AWCStream.chunkName(type)) of stream \(s) points outside the file; table not trusted.")
                    return r
                }
                streams[s].chunks[c] = (type, off, size); o += 8
            }
        }
        // Single-stream format chunk: samples u32, loop i32, sample rate u16, headroom, loop begin/end,
        // play end u16, play begin u8, codec u8 (public CodeWalker layout; reported, not relied upon).
        for s in streams.indices {
            if let f = streams[s].chunks.first(where: { $0.type == 0xFA }), f.size >= 20 {
                streams[s].samples = u32(f.offset).map(Int.init)
                streams[s].sampleRate = u16(f.offset + 8)
                streams[s].codec = d[f.offset + 19]
            }
        }
        r.streams = streams
        if let s = streams.first(where: { $0.sampleRate != nil }) {
            r.sampleRate = s.sampleRate
            if let n = s.samples, let sr = s.sampleRate, sr > 0 { r.durationSeconds = Double(n) / Double(sr) }
        }
        return r
    }

    /// Exports a single-stream uncompressed (codec 0) AWC stream as a PCM WAV. Other codecs are refused.
    static func exportPCMWav(awc d: Data, stream s: AWCStream) throws -> Data {
        guard s.codec == 0, let rate = s.sampleRate, rate > 0, let data = s.chunks.first(where: { $0.type == 0x55 }) else {
            throw YTDError("Only uncompressed (PCM) AWC streams with a format chunk can be exported as WAV; this stream is \(s.codecName).")
        }
        let pcm = d.subdata(in: data.offset..<(data.offset + data.size))
        var w = Data("RIFF".utf8)
        func le32(_ v: UInt32) { w.append(contentsOf: (0..<4).map { UInt8((v >> UInt32(8 * $0)) & 0xFF) }) }
        func le16(_ v: UInt16) { w.append(UInt8(v & 0xFF)); w.append(UInt8(v >> 8)) }
        le32(UInt32(36 + pcm.count)); w.append(Data("WAVEfmt ".utf8)); le32(16); le16(1); le16(1)
        le32(UInt32(rate)); le32(UInt32(rate * 2)); le16(2); le16(16)
        w.append(Data("data".utf8)); le32(UInt32(pcm.count)); w.append(pcm)
        return w
    }
}
