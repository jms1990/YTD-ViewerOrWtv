import Foundation

// Audio optimisation for GTA V mods: AWC containers (loose, in ZIP/OIV packages, inside RPF archives) and PCM WAV.
//
// Evidence and limits (nothing here is invented; anything not documented is preserved unchanged):
// - AWC layout (header, stream table, 64-bit chunk table, chunk kinds, alignment 16 for data / 4 for markers, the
//   sorted chunk order and the chunk-index table) follows the public CodeWalker reader/writer, read as format
//   documentation; no code was copied (the repository has no licence file). Little-endian (PC) files only.
// - GTA ADPCM is IMA ADPCM in 2048-byte blocks: a 4-byte header (u16 step index, i16 predictor) then 2044 bytes of
//   nibbles, low nibble first (4088 samples per block). The IMA tables are the published IMA/DVI standard.
// - The base PC game itself uses codec 4 (ADPCM) for sound effects, and the iOS port's documentation reports whole
//   PC audio archives playing from Mods, so converting a PCM stream to the same ADPCM codec stays inside what the
//   game already decodes. It has NOT been tested in Black Port by YTD Studio.
// - Encrypted AWCs (whole file, or the per-data-chunk flag) need the game's key, which YTD Studio does not ship:
//   they are reported and preserved. Multichannel (streamed music/radio) AWCs are reported and preserved.
// - Loop, play-range and granular fields whose meaning is not documented keep their stream unchanged.

// MARK: Settings

enum AudioQuality: String, CaseIterable, Codable, Identifiable {
    case original = "Original Quality", ultra = "Ultra Quality", high = "High Quality", balanced = "Balanced",
         aggressive = "Aggressive", extreme = "Extreme Storage Saving", custom = "Custom"
    var id: String { rawValue }
    var explanation: String {
        switch self {
        case .original: return "Audio is left exactly as it is."
        case .ultra: return "Lossless only: sample rates above 48 kHz are lowered to 48 kHz (the rate the game mixes at); no codec change."
        case .high: return "PCM streams become GTA ADPCM (4:1, the codec the base game uses for sound effects); sample rates kept up to 48 kHz."
        case .balanced: return "GTA ADPCM and sample rates up to 32 kHz."
        case .aggressive: return "GTA ADPCM and sample rates up to 24 kHz: noticeably duller gunshots and cracks."
        case .extreme: return "GTA ADPCM and sample rates up to 16 kHz: smallest files, clearly lower quality."
        case .custom: return "Your own codec, sample-rate and size limits."
        }
    }
}

struct AudioSettings: Codable, Equatable {
    var quality: AudioQuality = .original
    /// Convert PCM streams to GTA ADPCM (lossy, 4:1). PCM WAV files are never converted to ADPCM WAV.
    var convertPCMToADPCM = false
    /// 0 = keep every sample rate. Streams above this are resampled (only where every timing field can be scaled).
    var maxSampleRate = 0
    /// Lowest rate ever produced by resampling.
    var minSampleRate = 16_000
    /// Convert 24/32-bit and float PCM WAV to 16-bit (WAV only; AWC PCM is already 16-bit).
    var wavTo16Bit = false
    /// Optional target: if an AWC is still above this after the chosen settings, rates are lowered step by step
    /// (never below `minSampleRate`) until it fits; if it can't fit it is reported, not forced.
    var maxOutputBytes: Int? = nil
    /// Decoded-PCM budget per file, in MB (0 = none): reported when exceeded, used like `maxOutputBytes`.
    var memoryBudgetMB = 0

    var enabled: Bool { convertPCMToADPCM || maxSampleRate > 0 || wavTo16Bit || maxOutputBytes != nil || memoryBudgetMB > 0 }

    static func preset(_ q: AudioQuality) -> AudioSettings {
        var s = AudioSettings(); s.quality = q
        switch q {
        case .original, .custom: break
        case .ultra: s.maxSampleRate = 48_000
        case .high: s.convertPCMToADPCM = true; s.maxSampleRate = 48_000; s.wavTo16Bit = true
        case .balanced: s.convertPCMToADPCM = true; s.maxSampleRate = 32_000; s.wavTo16Bit = true
        case .aggressive: s.convertPCMToADPCM = true; s.maxSampleRate = 24_000; s.wavTo16Bit = true
        case .extreme: s.convertPCMToADPCM = true; s.maxSampleRate = 16_000; s.minSampleRate = 11_025; s.wavTo16Bit = true
        }
        return s
    }

    static let key = "processing.audio"
    static func current(_ d: UserDefaults = .standard) -> AudioSettings {
        guard let data = d.data(forKey: key), let s = try? JSONDecoder().decode(AudioSettings.self, from: data) else { return AudioSettings() }
        return s
    }
    func save(_ d: UserDefaults = .standard) { if let data = try? JSONEncoder().encode(self) { d.set(data, forKey: Self.key) } }
}

// MARK: GTA ADPCM (IMA, 2048-byte blocks)

enum GTAADPCM {
    static let blockBytes = 2048, headerBytes = 4
    static let samplesPerBlock = (blockBytes - headerBytes) * 2
    private static let indexTable: [Int] = [-1, -1, -1, -1, 2, 4, 6, 8, -1, -1, -1, -1, 2, 4, 6, 8]
    private static let stepTable: [Int] = [
        7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118,
        130, 143, 157, 173, 190, 209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166,
        1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660, 4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845,
        8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767]

    /// Bytes needed for `samples` samples: whole blocks plus a final partial block (header + ceil(n/2) bytes).
    static func encodedBytes(samples: Int) -> Int {
        let full = samples / samplesPerBlock, rest = samples % samplesPerBlock
        return full * blockBytes + (rest > 0 ? headerBytes + (rest + 1) / 2 : 0)
    }

    static func encode(_ pcm: [Int16]) -> Data {
        var out = Data(count: encodedBytes(samples: pcm.count))
        out.withUnsafeMutableBytes { (o: UnsafeMutableRawBufferPointer) in
            var w = 0, i = 0
            var predictor = 0, index = 0
            func nibble(_ sample: Int) -> UInt8 {
                var delta = sample - predictor
                var v: UInt8 = 0
                if delta < 0 { v = 8; delta = -delta }
                var step = stepTable[index], diff = step >> 3
                if delta >= step { v |= 4; delta -= step; diff += step }
                step >>= 1
                if delta >= step { v |= 2; delta -= step; diff += step }
                step >>= 1
                if delta >= step { v |= 1; diff += step }
                predictor += (v & 8) != 0 ? -diff : diff
                predictor = min(32767, max(-32768, predictor))
                index = min(88, max(0, index + indexTable[Int(v)]))
                return v
            }
            while i < pcm.count {
                // Block header: the decoder starts each block from this state.
                o[w] = UInt8(index & 0xFF); o[w + 1] = 0
                let p = UInt16(bitPattern: Int16(predictor)); o[w + 2] = UInt8(p & 0xFF); o[w + 3] = UInt8(p >> 8)
                w += headerBytes
                let n = min(samplesPerBlock, pcm.count - i)
                var j = 0
                while j < n {
                    let lo = nibble(Int(pcm[i + j]))
                    let hi: UInt8 = j + 1 < n ? nibble(Int(pcm[i + j + 1])) : 0
                    o[w] = lo | (hi << 4); w += 1; j += 2
                }
                i += n
            }
        }
        return out
    }

    /// Decodes `samples` samples (the format chunk's count). Throws when the data is shorter than that.
    static func decode(_ d: Data, samples: Int) throws -> [Int16] {
        guard d.count >= encodedBytes(samples: samples) else {
            throw YTDError("ADPCM data holds \(d.count) bytes; \(samples) samples need \(encodedBytes(samples: samples)).")
        }
        var out = [Int16](repeating: 0, count: samples)
        d.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            var r = 0, produced = 0
            while produced < samples {
                var index = min(88, Int(b[r])), predictor = Int(Int16(bitPattern: UInt16(b[r + 2]) | UInt16(b[r + 3]) << 8))
                r += headerBytes
                let n = min(samplesPerBlock, samples - produced)
                var j = 0
                func step(_ nib: UInt8) {
                    let s = stepTable[index]
                    var diff = s >> 3
                    if nib & 4 != 0 { diff += s }
                    if nib & 2 != 0 { diff += s >> 1 }
                    if nib & 1 != 0 { diff += s >> 2 }
                    predictor += nib & 8 != 0 ? -diff : diff
                    predictor = min(32767, max(-32768, predictor))
                    index = min(88, max(0, index + indexTable[Int(nib)]))
                    out[produced + j] = Int16(predictor); j += 1
                }
                while j < n {
                    let byte = b[r]; r += 1
                    step(byte & 0x0F)
                    if j < n { step(byte >> 4) }
                }
                produced += n
            }
        }
        return out
    }
}

// MARK: Resampling (windowed sinc, band-limited)

enum PCMResampler {
    /// Band-limited resampling: a Blackman-windowed sinc low-pass at 95 % of the lower Nyquist frequency.
    /// Duration is kept: `round(n × to / from)` samples.
    static func resample(_ x: [Int16], from: Int, to: Int) -> [Int16] {
        guard from > 0, to > 0, from != to, !x.isEmpty else { return x }
        let ratio = Double(to) / Double(from)
        let outCount = max(1, Int((Double(x.count) * ratio).rounded()))
        let cutoff = 0.5 * min(1, ratio) * 0.95          // cycles per input sample
        let zeros = 12.0
        let half = zeros / (2 * cutoff)                    // kernel half-width in input samples
        var y = [Int16](repeating: 0, count: outCount)
        for n in 0..<outCount {
            let t = Double(n) / ratio
            let lo = max(0, Int((t - half).rounded(.up))), hi = min(x.count - 1, Int((t + half).rounded(.down)))
            var acc = 0.0, norm = 0.0
            if lo <= hi {
                for k in lo...hi {
                    let d = t - Double(k)
                    let a = 2 * cutoff * d
                    let sinc = abs(a) < 1e-9 ? 1.0 : sin(Double.pi * a) / (Double.pi * a)
                    let wpos = (d / half + 1) / 2              // 0…1 across the window
                    let w = 0.42 - 0.5 * cos(2 * Double.pi * wpos) + 0.08 * cos(4 * Double.pi * wpos)
                    let h = sinc * w
                    acc += Double(x[k]) * h; norm += h
                }
            }
            let v = norm != 0 ? acc / norm : 0
            y[n] = Int16(max(-32768, min(32767, v.rounded())))
        }
        return y
    }
}

// MARK: AWC container model (unencrypted little-endian)

struct AWCContainer {
    struct Chunk { var type: UInt8; var data: Data }
    struct Stream { var id: UInt32; var chunks: [Chunk] }
    var version: UInt16, flags: UInt16
    var streams: [Stream]

    static let data: UInt8 = 0x55, format: UInt8 = 0xFA, peak: UInt8 = 0x36, markers: UInt8 = 0xBD, seektable: UInt8 = 0xA3
    static let streamformat: UInt8 = 0x48, mid: UInt8 = 0x68, animation: UInt8 = 0x5C, gesture: UInt8 = 0x2B
    static let granulargrains: UInt8 = 0x5A, granularloops: UInt8 = 0xD9

    var hasChunkIndices: Bool { flags & 1 != 0 }
    var singleChannelEncrypted: Bool { flags & 2 != 0 }
    var multiChannel: Bool { flags & 4 != 0 }
    var multiChannelEncrypted: Bool { flags & 8 != 0 }

    enum ParseError: Error, CustomStringConvertible {
        case encrypted, bigEndian, damaged(String)
        var description: String {
            switch self {
            case .encrypted: return "encrypted with the game's key (not included in YTD Studio): preserved unchanged"
            case .bigEndian: return "console (big-endian) AWC: only PC files are rebuilt; preserved unchanged"
            case .damaged(let w): return "not a valid AWC (\(w)): preserved unchanged"
            }
        }
    }

    static func sortOrder(_ t: UInt8) -> Int {
        switch t {
        case data, mid: return 3
        case markers, granulargrains, granularloops, animation, gesture: return 2
        case seektable: return 1
        default: return 0
        }
    }
    static func align(_ t: UInt8) -> Int {
        switch t { case data, mid: return 16; case markers, granulargrains, granularloops: return 4; default: return 0 }
    }

    static func parse(_ d: Data) throws -> AWCContainer {
        guard d.count >= 16 else { throw ParseError.damaged("shorter than its header") }
        let magic = d.awc32(0)
        if magic == 0x4144_4154 { throw ParseError.bigEndian }
        guard magic == 0x5441_4441 else { throw ParseError.encrypted }
        let version = d.awc16(4), flags = d.awc16(6)
        let count = Int(d.awc32(8))
        guard count > 0, count <= 65_535 else { throw ParseError.damaged("stream count \(count)") }
        var o = 16 + (flags & 1 != 0 ? 2 * count : 0)
        guard o + 4 * count <= d.count else { throw ParseError.damaged("stream table beyond the file") }
        var infos: [(UInt32, Int)] = []
        for i in 0..<count { let v = d.awc32(o + 4 * i); infos.append((v & 0x1FFF_FFFF, Int(v >> 29))) }
        o += 4 * count
        var streams: [Stream] = []
        var ranges: [(Int, Int)] = []
        for (id, n) in infos {
            var s = Stream(id: id, chunks: [])
            for _ in 0..<n {
                guard o + 8 <= d.count else { throw ParseError.damaged("chunk table beyond the file") }
                let v = UInt64(d.awc32(o)) | UInt64(d.awc32(o + 4)) << 32
                o += 8
                let type = UInt8(v >> 56), size = Int((v >> 28) & 0x0FFF_FFFF), off = Int(v & 0x0FFF_FFFF)
                guard off >= 0, size >= 0, off + size <= d.count else { throw ParseError.damaged("chunk outside the file") }
                s.chunks.append(Chunk(type: type, data: d.subdata(in: (d.startIndex + off)..<(d.startIndex + off + size))))
                ranges.append((off, size))
            }
            streams.append(s)
        }
        let c = AWCContainer(version: version, flags: flags, streams: streams)
        if c.singleChannelEncrypted || c.multiChannelEncrypted { throw ParseError.encrypted }
        return c
    }

    func write() -> Data {
        var out = Data()
        let chunkCount = streams.reduce(0) { $0 + $1.chunks.count }
        let infoStart = 16 + (hasChunkIndices ? 2 * streams.count : 0)
        var offset = infoStart + 4 * streams.count + 8 * chunkCount
        // Layout: chunks of every stream, stably sorted by kind order (format/peak, seektable, markers…, data).
        var order: [(s: Int, c: Int)] = []
        for (si, s) in streams.enumerated() { for ci in s.chunks.indices { order.append((si, ci)) } }
        let sorted = order.enumerated().sorted { a, b in
            let x = Self.sortOrder(streams[a.element.s].chunks[a.element.c].type), y = Self.sortOrder(streams[b.element.s].chunks[b.element.c].type)
            return x != y ? x < y : a.offset < b.offset
        }.map(\.element)
        var placed = [[Int]](streams.map { Array(repeating: 0, count: $0.chunks.count) })
        for p in sorted {
            let a = Self.align(streams[p.s].chunks[p.c].type)
            if a > 0 { offset += (a - offset % a) % a }
            placed[p.s][p.c] = offset
            offset += streams[p.s].chunks[p.c].data.count
        }
        out.awcPut32(0x5441_4441); out.awcPut16(version); out.awcPut16(flags)
        out.awcPut32(UInt32(streams.count)); out.awcPut32(UInt32(infoStart + 4 * streams.count + 8 * chunkCount))
        if hasChunkIndices {
            var first = 0
            for s in streams { out.awcPut16(UInt16(truncatingIfNeeded: first)); first += s.chunks.count }
        }
        for s in streams { out.awcPut32((s.id & 0x1FFF_FFFF) | UInt32(s.chunks.count) << 29) }
        for (si, s) in streams.enumerated() {
            for (ci, c) in s.chunks.enumerated() {
                let v = UInt64(placed[si][ci] & 0x0FFF_FFFF) | (UInt64(c.data.count & 0x0FFF_FFFF) << 28) | (UInt64(c.type) << 56)
                out.awcPut32(UInt32(v & 0xFFFF_FFFF)); out.awcPut32(UInt32(v >> 32))
            }
        }
        for p in sorted {
            let a = Self.align(streams[p.s].chunks[p.c].type)
            if a > 0 { let pad = (a - out.count % a) % a; if pad > 0 { out.append(Data(count: pad)) } }
            out.append(streams[p.s].chunks[p.c].data)
        }
        return out
    }
}

/// The 20/24-byte format chunk of a single-channel stream.
struct AWCFormat: Equatable {
    var samples: UInt32, loopPoint: Int32, sampleRate: UInt16, headroom: Int16
    var loopBegin: UInt16, loopEnd: UInt16, playEnd: UInt16, playBegin: UInt8, codec: UInt8
    var peak: UInt32?

    init?(_ d: Data) {
        guard d.count == 20 || d.count == 24 else { return nil }
        samples = d.awc32(0); loopPoint = Int32(bitPattern: d.awc32(4)); sampleRate = d.awc16(8); headroom = Int16(bitPattern: d.awc16(10))
        loopBegin = d.awc16(12); loopEnd = d.awc16(14); playEnd = d.awc16(16); playBegin = d[d.startIndex + 18]; codec = d[d.startIndex + 19]
        peak = d.count == 24 ? d.awc32(20) : nil
    }
    var data: Data {
        var o = Data()
        o.awcPut32(samples); o.awcPut32(UInt32(bitPattern: loopPoint)); o.awcPut16(sampleRate); o.awcPut16(UInt16(bitPattern: headroom))
        o.awcPut16(loopBegin); o.awcPut16(loopEnd); o.awcPut16(playEnd); o.append(playBegin); o.append(codec)
        if let peak { o.awcPut32(peak) }
        return o
    }
    var codecName: String { codec == 0 ? "PCM 16-bit" : codec == 4 ? "GTA ADPCM" : String(format: "codec 0x%02X (not decodable here)", codec) }
    var durationSeconds: Double { sampleRate > 0 ? Double(samples) / Double(sampleRate) : 0 }
}

// MARK: Results

struct AudioStreamChange: Identifiable, Equatable {
    var id: UInt32
    var codecBefore: String, codecAfter: String
    var rateBefore: Int, rateAfter: Int
    var samplesBefore: Int, samplesAfter: Int
    var bytesBefore: Int, bytesAfter: Int
    var decodedPCMBytes: Int
    var note: String
    var durationBefore: Double { rateBefore > 0 ? Double(samplesBefore) / Double(rateBefore) : 0 }
    var durationAfter: Double { rateAfter > 0 ? Double(samplesAfter) / Double(rateAfter) : 0 }
    var changed: Bool { codecBefore != codecAfter || rateBefore != rateAfter }
}

struct AudioOptimizeResult {
    var data: Data?                     // nil = keep the original
    var streams: [AudioStreamChange] = []
    var notes: [String] = []
    var verification: [String] = []     // what was re-read and checked in the output
    var bytesBefore = 0, bytesAfter = 0
}

// MARK: Optimiser

enum AudioOptimizer {
    /// Signal-to-noise ratio (dB) of `y` against `x` over their common length.
    static func snr(_ x: [Int16], _ y: [Int16]) -> Double {
        let n = min(x.count, y.count)
        guard n > 0 else { return 0 }
        var s = 0.0, e = 0.0
        for i in 0..<n { let a = Double(x[i]), b = Double(y[i]); s += a * a; e += (a - b) * (a - b) }
        if e == 0 { return 200 }
        return s == 0 ? 0 : 10 * log10(s / e)
    }

    static func pcm16(_ d: Data, samples: Int) -> [Int16] {
        let n = min(samples, d.count / 2)
        var out = [Int16](repeating: 0, count: n)
        d.withUnsafeBytes { (b: UnsafeRawBufferPointer) in for i in 0..<n { out[i] = Int16(bitPattern: UInt16(b[2 * i]) | UInt16(b[2 * i + 1]) << 8) } }
        return out
    }
    static func pcm16Data(_ x: [Int16]) -> Data {
        var d = Data(count: x.count * 2)
        d.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in for (i, v) in x.enumerated() { let u = UInt16(bitPattern: v); b[2 * i] = UInt8(u & 0xFF); b[2 * i + 1] = UInt8(u >> 8) } }
        return d
    }

    /// Peak chunk as the writer computes it: per 4096-sample block, min(|s| × 2, 65535); block 0 goes in the format chunk.
    static func peaks(_ x: [Int16]) -> (first: UInt16, rest: [UInt16]) {
        func peak(_ b: Int) -> UInt16 {
            var p = 0
            let lo = b * 4096, hi = min(x.count, lo + 4096)
            if lo < hi { for i in lo..<hi { p = max(p, min(abs(Int(x[i])) * 2, 65535)) } }
            return UInt16(p)
        }
        let count = max(0, (x.count - 4096) / 4096)
        return (peak(0), (0..<count).map { peak($0 + 1) })
    }

    /// Rebuilds an unencrypted PC AWC with `settings`. Every stream that can't be changed safely is kept byte-for-byte.
    static func optimizeAWC(_ original: Data, name: String, settings: AudioSettings) -> AudioOptimizeResult {
        var r = AudioOptimizeResult(); r.bytesBefore = original.count
        guard settings.enabled else { r.notes.append("audio settings: Original Quality — unchanged"); return r }
        var awc: AWCContainer
        do { awc = try AWCContainer.parse(original) } catch { r.notes.append("\(name): \(error)"); return r }
        if awc.multiChannel {
            r.notes.append("\(name): multichannel streamed AWC (music/radio layout with interleaved blocks) — rebuilding it is not implemented; preserved unchanged")
            return r
        }
        func plan(limitRate: Int) -> (AWCContainer, [AudioStreamChange], [String]) {
            var out = awc, changes: [AudioStreamChange] = [], notes: [String] = []
            for si in out.streams.indices {
                let s = out.streams[si]
                guard let fi = s.chunks.firstIndex(where: { $0.type == AWCContainer.format }), var f = AWCFormat(s.chunks[fi].data),
                      let di = s.chunks.firstIndex(where: { $0.type == AWCContainer.data }) else { continue }
                let id = String(format: "0x%08X", s.id)
                let kinds = Set(s.chunks.map(\.type))
                let before = AudioStreamChange(id: s.id, codecBefore: f.codecName, codecAfter: f.codecName, rateBefore: Int(f.sampleRate), rateAfter: Int(f.sampleRate),
                                               samplesBefore: Int(f.samples), samplesAfter: Int(f.samples), bytesBefore: s.chunks[di].data.count,
                                               bytesAfter: s.chunks[di].data.count, decodedPCMBytes: Int(f.samples) * 2, note: "unchanged")
                guard f.codec == 0 || f.codec == 4 else { var c = before; c.note = "codec \(f.codec) is not decodable here: kept"; changes.append(c); continue }
                // Undocumented timing fields: the stream is kept exactly.
                if f.loopPoint >= 0 || f.loopBegin != 0 || f.loopEnd != 0 || f.playEnd != 0 || f.playBegin != 0 {
                    var c = before; c.note = "loop/play-range fields set (meaning not documented): kept"; changes.append(c); continue
                }
                if kinds.contains(AWCContainer.seektable) || kinds.contains(AWCContainer.mid) {
                    var c = before; c.note = "seek table / MIDI chunk present: kept"; changes.append(c); continue
                }
                let timingLocked = !kinds.isDisjoint(with: [AWCContainer.animation, AWCContainer.gesture, AWCContainer.granulargrains, AWCContainer.granularloops])
                var targetRate = Int(f.sampleRate)
                if limitRate > 0, targetRate > limitRate, !timingLocked { targetRate = max(settings.minSampleRate, limitRate) }
                let toADPCM = settings.convertPCMToADPCM && f.codec == 0
                guard targetRate != Int(f.sampleRate) || toADPCM else {
                    var c = before; if timingLocked && limitRate > 0 && Int(f.sampleRate) > limitRate { c.note = "animation/gesture/granular timing chunk: rate kept" }
                    changes.append(c); continue
                }
                // Decode, resample, re-encode in the stream's own codec (or ADPCM when converting PCM).
                let source: [Int16]
                do { source = f.codec == 4 ? try GTAADPCM.decode(s.chunks[di].data, samples: Int(f.samples)) : pcm16(s.chunks[di].data, samples: Int(f.samples)) }
                catch { var c = before; c.note = "data does not decode (\(error.localizedDescription)): kept"; changes.append(c); continue }
                guard source.count == Int(f.samples) else { var c = before; c.note = "data chunk shorter than its sample count: kept"; changes.append(c); continue }
                let resampled = PCMResampler.resample(source, from: Int(f.sampleRate), to: targetRate)
                let codec: UInt8 = toADPCM ? 4 : f.codec
                let encoded = codec == 4 ? GTAADPCM.encode(resampled) : pcm16Data(resampled)
                let ratio = Double(targetRate) / Double(f.sampleRate)
                f.samples = UInt32(resampled.count); f.sampleRate = UInt16(targetRate); f.codec = codec
                // Peak values describe what the game will decode: computed from the decoded output.
                let decodedOut = codec == 4 ? ((try? GTAADPCM.decode(encoded, samples: resampled.count)) ?? resampled) : resampled
                let pk = peaks(decodedOut)
                if let p = f.peak { f.peak = (p & 0xFFFF_0000) | UInt32(pk.first) }
                var chunks = s.chunks
                chunks[fi].data = f.data
                chunks[di].data = encoded
                if let pi = chunks.firstIndex(where: { $0.type == AWCContainer.peak }) {
                    if pk.rest.isEmpty { chunks.remove(at: pi) } else {
                        var pd = Data(); for v in pk.rest { pd.awcPut16(v) }; chunks[pi].data = pd
                    }
                }
                if ratio != 1, let mi = chunks.firstIndex(where: { $0.type == AWCContainer.markers }) {
                    // Markers: 16 bytes each (name hash, value, sample offset, unused): offsets scaled to the new rate.
                    var m = chunks[mi].data
                    var o = 0
                    while o + 16 <= m.count {
                        let off = m.awc32(o + 8)
                        let scaled = UInt32(min(Double(UInt32.max), (Double(off) * ratio).rounded()))
                        m.replaceSubrange((m.startIndex + o + 8)..<(m.startIndex + o + 12), with: withUnsafeBytes(of: scaled.littleEndian) { Data($0) })
                        o += 16
                    }
                    chunks[mi].data = m
                }
                out.streams[si].chunks = chunks
                changes.append(AudioStreamChange(id: s.id, codecBefore: before.codecBefore, codecAfter: f.codecName, rateBefore: before.rateBefore, rateAfter: targetRate,
                                                 samplesBefore: before.samplesBefore, samplesAfter: resampled.count, bytesBefore: before.bytesBefore, bytesAfter: encoded.count,
                                                 decodedPCMBytes: resampled.count * 2, note: [toADPCM ? "PCM → GTA ADPCM" : nil, targetRate != before.rateBefore ? "\(before.rateBefore) → \(targetRate) Hz" : nil].compactMap { $0 }.joined(separator: ", ")))
                _ = id
            }
            return (out, changes, notes)
        }
        var limit = settings.maxSampleRate
        var (out, changes, notes) = plan(limitRate: limit)
        var rebuilt = out.write()
        // Size / decoded-memory target: lower rates step by step (never below the minimum), then report if still over.
        let memLimit = settings.memoryBudgetMB > 0 ? settings.memoryBudgetMB << 20 : Int.max
        func over(_ d: Data, _ c: [AudioStreamChange]) -> Bool {
            (settings.maxOutputBytes.map { d.count > $0 } ?? false) || c.reduce(0) { $0 + $1.decodedPCMBytes } > memLimit
        }
        let ladder = [44_100, 32_000, 24_000, 22_050, 16_000, 11_025].filter { $0 >= settings.minSampleRate }
        var step = 0
        while over(rebuilt, changes), step < ladder.count {
            let next = ladder[step]; step += 1
            if limit != 0 && next >= limit { continue }
            limit = next
            (out, changes, notes) = plan(limitRate: limit)
            rebuilt = out.write()
        }
        if over(rebuilt, changes) {
            r.notes.append("\(name): still above the size / decoded-memory target at \(settings.minSampleRate) Hz; nothing lower is produced (quality floor)")
        }
        r.notes += notes
        r.streams = changes
        guard changes.contains(where: \.changed) else { r.notes.append("\(name): no stream could be changed safely with these settings"); return r }
        // Verification: re-open the rebuilt file and compare it with the plan and the original.
        do {
            let back = try AWCContainer.parse(rebuilt)
            guard back.streams.count == awc.streams.count, back.version == awc.version, back.flags == awc.flags else { throw YTDError("stream count or header changed") }
            for (a, b) in zip(awc.streams, back.streams) {
                guard a.id == b.id else { throw YTDError(String(format: "stream id 0x%08X changed", a.id)) }
                let change = changes.first { $0.id == a.id }
                if change?.changed != true {
                    guard a.chunks.map(\.type) == b.chunks.map(\.type), zip(a.chunks, b.chunks).allSatisfy({ $0.data == $1.data }) else {
                        throw YTDError(String(format: "unchanged stream 0x%08X is not byte-identical", a.id))
                    }
                    continue
                }
                guard let c = change, let fd = b.chunks.first(where: { $0.type == AWCContainer.format }), let f = AWCFormat(fd.data),
                      let dd = b.chunks.first(where: { $0.type == AWCContainer.data }) else { throw YTDError("format/data chunk missing after rebuild") }
                guard Int(f.samples) == c.samplesAfter, Int(f.sampleRate) == c.rateAfter, abs(f.durationSeconds - c.durationBefore) <= 2.0 / Double(max(1, c.rateAfter)) + 1e-6 else {
                    throw YTDError(String(format: "stream 0x%08X duration or sample count is wrong", a.id))
                }
                let decoded = f.codec == 4 ? try GTAADPCM.decode(dd.data, samples: Int(f.samples)) : pcm16(dd.data, samples: Int(f.samples))
                guard decoded.count == Int(f.samples) else { throw YTDError(String(format: "stream 0x%08X decodes to the wrong length", a.id)) }
                // Other chunks: same kinds, unchanged content except peak and (when resampled) markers.
                let fixed = a.chunks.filter { ![AWCContainer.format, AWCContainer.data, AWCContainer.peak, AWCContainer.markers].contains($0.type) }
                let fixedB = b.chunks.filter { ![AWCContainer.format, AWCContainer.data, AWCContainer.peak, AWCContainer.markers].contains($0.type) }
                guard fixed.map(\.type) == fixedB.map(\.type), zip(fixed, fixedB).allSatisfy({ $0.data == $1.data }) else {
                    throw YTDError(String(format: "stream 0x%08X lost or changed a chunk", a.id))
                }
                // Quality: when the rate is unchanged, the decoded output is compared with the original samples.
                if c.rateAfter == c.rateBefore, let fa = a.chunks.first(where: { $0.type == AWCContainer.format }).flatMap({ AWCFormat($0.data) }),
                   let da = a.chunks.first(where: { $0.type == AWCContainer.data }) {
                    let src = fa.codec == 4 ? try GTAADPCM.decode(da.data, samples: Int(fa.samples)) : pcm16(da.data, samples: Int(fa.samples))
                    let q = snr(src, decoded)
                    r.verification.append(String(format: "0x%08X: decodes to %d samples at %d Hz (%.3f s, unchanged), %.1f dB SNR against the original", a.id, decoded.count, c.rateAfter, c.durationAfter, q))
                    if q < 12 { throw YTDError(String(format: "stream 0x%08X decodes with only %.1f dB SNR: rejected", a.id, q)) }
                } else {
                    r.verification.append(String(format: "0x%08X: decodes to %d samples at %d Hz (%.3f s, was %.3f s)", a.id, decoded.count, c.rateAfter, c.durationAfter, c.durationBefore))
                }
            }
            // The independent inspector must also read it.
            let check = AudioEngine.awc(rebuilt)
            guard check.streams.count == awc.streams.count else { throw YTDError("the AWC inspector reads a different stream table") }
        } catch {
            r.notes.append("\(name): rebuilt AWC failed verification (\(error.localizedDescription)); original kept")
            r.verification.removeAll()
            return r
        }
        guard rebuilt.count < original.count else {
            r.notes.append("\(name): rebuilt AWC is not smaller (\(rebuilt.count) vs \(original.count) bytes); original kept")
            return r
        }
        r.data = rebuilt; r.bytesAfter = rebuilt.count
        return r
    }

    /// PCM WAV: lower the sample rate and/or convert to 16-bit. Channel count and duration are kept; never ADPCM.
    static func optimizeWAV(_ original: Data, name: String, settings: AudioSettings) -> AudioOptimizeResult {
        var r = AudioOptimizeResult(); r.bytesBefore = original.count
        guard settings.enabled else { return r }
        guard original.count >= 12, original.prefix(4) == Data("RIFF".utf8), original.subdata(in: 8..<12) == Data("WAVE".utf8) else {
            r.notes.append("\(name): not a RIFF WAVE file; preserved"); return r
        }
        var o = 12
        var fmt: (tag: UInt16, ch: Int, rate: Int, bits: Int, align: Int)?
        var payload: Range<Int>?
        while o + 8 <= original.count {
            let id = String(bytes: original.subdata(in: o..<(o + 4)), encoding: .ascii) ?? "????"
            let size = Int(original.awc32(o + 4))
            guard o + 8 + size <= original.count else { break }
            if id == "fmt ", size >= 16 {
                fmt = (original.awc16(o + 8), Int(original.awc16(o + 10)), Int(original.awc32(o + 12)), Int(original.awc16(o + 22)), Int(original.awc16(o + 20)))
                if fmt!.tag == 0xFFFE, size >= 40 { fmt!.tag = original.awc16(o + 8 + 24) }   // WAVE_FORMAT_EXTENSIBLE subformat
            } else if id == "data" { payload = (o + 8)..<(o + 8 + size) }
            o += 8 + size + (size & 1)
        }
        guard let f = fmt, let p = payload, f.ch > 0, f.ch <= 8, f.rate > 0, f.align == f.ch * f.bits / 8 else {
            r.notes.append("\(name): WAV without a readable fmt/data pair; preserved"); return r
        }
        guard (f.tag == 1 && [8, 16, 24, 32].contains(f.bits)) || (f.tag == 3 && f.bits == 32) else {
            r.notes.append("\(name): WAV codec tag 0x\(String(f.tag, radix: 16)) is compressed or unsupported here; preserved"); return r
        }
        let frames = p.count / f.align
        let targetRate = settings.maxSampleRate > 0 && f.rate > settings.maxSampleRate ? max(settings.minSampleRate, settings.maxSampleRate) : f.rate
        let to16 = settings.wavTo16Bit && f.bits != 16
        guard targetRate != f.rate || to16 else { r.notes.append("\(name): already within the audio settings"); return r }
        // De-interleave to 16-bit channels (dither-free rounding: deterministic and reproducible).
        var chans = [[Int16]](repeating: [Int16](repeating: 0, count: frames), count: f.ch)
        original.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
            for i in 0..<frames {
                for c in 0..<f.ch {
                    let s = p.lowerBound + i * f.align + c * f.bits / 8
                    let v: Int
                    switch (f.tag, f.bits) {
                    case (1, 8): v = (Int(b[s]) - 128) << 8
                    case (1, 16): v = Int(Int16(bitPattern: UInt16(b[s]) | UInt16(b[s + 1]) << 8))
                    case (1, 24): v = Int(Int32(bitPattern: UInt32(b[s]) << 8 | UInt32(b[s + 1]) << 16 | UInt32(b[s + 2]) << 24) >> 16)
                    case (1, 32): v = Int(Int32(bitPattern: UInt32(b[s]) | UInt32(b[s + 1]) << 8 | UInt32(b[s + 2]) << 16 | UInt32(b[s + 3]) << 24) >> 16)
                    default:
                        let fl = Float(bitPattern: UInt32(b[s]) | UInt32(b[s + 1]) << 8 | UInt32(b[s + 2]) << 16 | UInt32(b[s + 3]) << 24)
                        v = Int((max(-1, min(1, fl.isFinite ? fl : 0)) * 32767).rounded())
                    }
                    chans[c][i] = Int16(max(-32768, min(32767, v)))
                }
            }
        }
        // 16-bit sources at the same rate are not touched: only higher depths are converted.
        if f.bits == 16 && targetRate == f.rate { return r }
        let outChans = chans.map { PCMResampler.resample($0, from: f.rate, to: targetRate) }
        let n = outChans.first?.count ?? 0
        var w = Data("RIFF".utf8)
        let dataBytes = n * f.ch * 2
        w.awcPut32(UInt32(36 + dataBytes)); w.append(Data("WAVEfmt ".utf8)); w.awcPut32(16); w.awcPut16(1); w.awcPut16(UInt16(f.ch))
        w.awcPut32(UInt32(targetRate)); w.awcPut32(UInt32(targetRate * f.ch * 2)); w.awcPut16(UInt16(f.ch * 2)); w.awcPut16(16)
        w.append(Data("data".utf8)); w.awcPut32(UInt32(dataBytes))
        var body = Data(count: dataBytes)
        body.withUnsafeMutableBytes { (b: UnsafeMutableRawBufferPointer) in
            for i in 0..<n { for c in 0..<f.ch { let u = UInt16(bitPattern: outChans[c][i]); let k = (i * f.ch + c) * 2; b[k] = UInt8(u & 0xFF); b[k + 1] = UInt8(u >> 8) } }
        }
        w.append(body)
        // Verification: re-read with the inspector; channels and duration must match.
        let back = AudioEngine.wav(w)
        let durBefore = Double(frames) / Double(f.rate)
        guard back.channels == f.ch, back.sampleRate == targetRate, let d = back.durationSeconds, abs(d - durBefore) <= 1.0 / Double(targetRate) + 1e-6 else {
            r.notes.append("\(name): rebuilt WAV failed verification; original kept"); return r
        }
        guard w.count < original.count else { r.notes.append("\(name): rebuilt WAV is not smaller; original kept"); return r }
        r.streams = [AudioStreamChange(id: 0, codecBefore: "PCM \(f.bits)-bit", codecAfter: "PCM 16-bit", rateBefore: f.rate, rateAfter: targetRate,
                                       samplesBefore: frames, samplesAfter: n, bytesBefore: p.count, bytesAfter: dataBytes, decodedPCMBytes: dataBytes,
                                       note: "\(f.ch) channel(s) kept")]
        r.verification.append(String(format: "re-read: %d channel(s), %d Hz, %.3f s (was %.3f s)", f.ch, targetRate, d, durBefore))
        r.data = w; r.bytesAfter = w.count
        return r
    }

    /// Memory to rebuild one audio file: the file, its decoded 16-bit samples (up to 4× an ADPCM file), the resampled
    /// copy and the encoded output — about 10× the encoded size, estimated before it is opened.
    static func memoryEstimate(bytes: Int, label: String) -> OperationEstimate {
        OperationEstimate(label: label, peakBytes: UInt64(max(0, bytes)) * 10)
    }

    /// Dispatch by content. Ogg/MP3 are inspected only: YTD Studio has no Vorbis/Opus/MP3 encoder.
    static func optimize(_ data: Data, name: String, settings: AudioSettings) -> AudioOptimizeResult {
        let ext = (name as NSString).pathExtension.lowercased()
        if ext == "awc" { return optimizeAWC(data, name: name, settings: settings) }
        if ext == "wav" { return optimizeWAV(data, name: name, settings: settings) }
        var r = AudioOptimizeResult(); r.bytesBefore = data.count
        if settings.enabled {
            switch ext {
            case "rel", "dat54", "dat151", "dat4", "dat10", "dat15", "dat16", "dat22":
                r.notes.append("\(name): audio configuration (hashed sound references) — never rewritten")
            case "ogg", "mp3", "opus": r.notes.append("\(name): \(ext.uppercased()) re-encoding is not available in YTD Studio (no encoder included); preserved")
            default: break
            }
        }
        return r
    }
}

// MARK: Weapon Audio Inspector

struct WeaponAudioFinding: Identifiable {
    enum Severity: String { case ok = "OK", info = "Info", warning = "Warning", problem = "Problem" }
    var id = UUID()
    var path: String
    var severity: Severity
    var message: String
}

struct WeaponAudioReport {
    var files: [(path: String, kind: String, bytes: Int, streams: Int, codecs: [String], rates: [Int], seconds: Double, decodedBytes: Int, weapon: Bool)] = []
    var findings: [WeaponAudioFinding] = []
    var encodedBytes: Int { files.reduce(0) { $0 + $1.bytes } }
    var decodedBytes: Int { files.reduce(0) { $0 + $1.decodedBytes } }
}

enum WeaponAudioInspector {
    static let weaponWords = ["weapon", "gun", "ptl_", "pistol", "rifle", "smg", "shotgun", "sniper", "mg_", "_mg", "minigun", "rpg",
                              "grenade", "suppress", "silenc", "reload", "shell", "casing", "shot", "fire", "assault", "carbine", "revolver"]
    static func isWeaponPath(_ p: String) -> Bool { let l = p.lowercased(); return weaponWords.contains { l.contains($0) } }

    /// `files`: (display path, readable URL). Reads headers and tables only (AWC data is mapped, not decoded).
    static func inspect(_ files: [(String, URL)], oversizedStreamBytes: Int = 8 << 20, longSeconds: Double = 30) -> WeaponAudioReport {
        var rep = WeaponAudioReport()
        var streamIDs: [UInt32: [String]] = [:]
        let rels = files.filter { ["rel"].contains(($0.0 as NSString).pathExtension.lowercased()) || $0.0.lowercased().contains(".dat54") || $0.0.lowercased().contains(".dat151") }
        for (path, url) in files {
            let ext = (path as NSString).pathExtension.lowercased()
            guard ["awc", "wav", "ogg", "mp3"].contains(ext) else { continue }
            // The mod's own (root) name is left out: a mod called "Weapon sounds" doesn't make every file in it a weapon sound.
            let inside = path.split(separator: "/")
            let weapon = isWeaponPath(inside.count > 1 ? inside.dropFirst().joined(separator: "/") : path)
            guard let d = try? Data(contentsOf: url, options: .mappedIfSafe) else {
                rep.findings.append(WeaponAudioFinding(path: path, severity: .problem, message: "could not be read")); continue
            }
            if ext == "awc" {
                do {
                    let c = try AWCContainer.parse(d)
                    var codecs = Set<String>(), rates = Set<Int>(), secs = 0.0, decoded = 0
                    if c.multiChannel { rep.findings.append(WeaponAudioFinding(path: path, severity: .info, message: "multichannel streamed container (music/radio style): inspected, not rebuilt")) }
                    var seen = Set<UInt32>()
                    for s in c.streams {
                        if !seen.insert(s.id).inserted { rep.findings.append(WeaponAudioFinding(path: path, severity: .problem, message: String(format: "stream id 0x%08X appears twice in the container (invalid resource ID)", s.id))) }
                        streamIDs[s.id, default: []].append(path)
                        guard let f = s.chunks.first(where: { $0.type == AWCContainer.format }).flatMap({ AWCFormat($0.data) }) else { continue }
                        codecs.insert(f.codecName); rates.insert(Int(f.sampleRate)); secs += f.durationSeconds; decoded += Int(f.samples) * 2
                        if f.codec != 0 && f.codec != 4 { rep.findings.append(WeaponAudioFinding(path: path, severity: .warning, message: String(format: "stream 0x%08X uses %@: inspected only", s.id, f.codecName))) }
                        if let dd = s.chunks.first(where: { $0.type == AWCContainer.data }) {
                            if f.codec == 4, dd.data.count < GTAADPCM.encodedBytes(samples: Int(f.samples)) {
                                rep.findings.append(WeaponAudioFinding(path: path, severity: .problem, message: String(format: "stream 0x%08X: ADPCM data is shorter than its %u samples (truncated)", s.id, f.samples)))
                            } else if f.codec == 0, dd.data.count < Int(f.samples) * 2 {
                                rep.findings.append(WeaponAudioFinding(path: path, severity: .problem, message: String(format: "stream 0x%08X: PCM data is shorter than its %u samples (truncated)", s.id, f.samples)))
                            }
                            if dd.data.count > oversizedStreamBytes {
                                rep.findings.append(WeaponAudioFinding(path: path, severity: .warning, message: String(format: "stream 0x%08X is %@ encoded — large for a sound effect", s.id, GraphicsBudget.mb(dd.data.count))))
                            }
                        }
                        if f.sampleRate > 48_000 { rep.findings.append(WeaponAudioFinding(path: path, severity: .info, message: String(format: "stream 0x%08X at %d Hz: above 48 kHz only costs space", s.id, Int(f.sampleRate)))) }
                        if weapon, f.durationSeconds > longSeconds { rep.findings.append(WeaponAudioFinding(path: path, severity: .info, message: String(format: "stream 0x%08X lasts %.0f s (long for a weapon sound: automatic-fire loop or a misplaced track?)", s.id, f.durationSeconds))) }
                    }
                    rep.files.append((path, "AWC", d.count, c.streams.count, codecs.sorted(), rates.sorted(), secs, decoded, weapon))
                } catch {
                    rep.files.append((path, "AWC", d.count, 0, [], [], 0, 0, weapon))
                    let text = "\(error)"
                    let cut = text.contains("beyond the file") || text.contains("outside the file") || text.contains("shorter than")
                    rep.findings.append(WeaponAudioFinding(path: path, severity: error is AWCContainer.ParseError && text.hasPrefix("encrypted") ? .info : .problem,
                                                           message: cut ? "truncated or damaged container (\(text)): the game would fail to read it" : text))
                }
            } else {
                let a = AudioEngine.inspect(name: path, data: d)
                rep.files.append((path, a.format, d.count, 1, [a.format], a.sampleRate.map { [$0] } ?? [], a.durationSeconds ?? 0,
                                  Int((a.durationSeconds ?? 0) * Double(a.sampleRate ?? 0)) * 2 * (a.channels ?? 1), weapon))
                for w in a.warnings { rep.findings.append(WeaponAudioFinding(path: path, severity: .info, message: w)) }
                if ext == "wav" || ext == "mp3" || ext == "ogg" {
                    rep.findings.append(WeaponAudioFinding(path: path, severity: .info, message: "the game plays sounds from AWC containers; a loose \(ext.uppercased()) is only used by scripts or by a tool that builds an AWC"))
                }
            }
        }
        // The same stream id in two containers of the import: the later one shadows the earlier in name lookups.
        for (id, paths) in streamIDs where Set(paths).count > 1 {
            rep.findings.append(WeaponAudioFinding(path: Set(paths).sorted().joined(separator: ", "), severity: .warning, message: String(format: "stream id 0x%08X is defined in more than one container", id)))
        }
        if rep.files.contains(where: \.weapon), rels.isEmpty {
            rep.findings.append(WeaponAudioFinding(path: "(mod)", severity: .info, message: "weapon audio replaces existing sounds only if its container and stream names match the game's; the mod has no sound-definition (REL/dat) file, which is normal for a replacement"))
        }
        for (p, _) in rels {
            rep.findings.append(WeaponAudioFinding(path: p, severity: .info, message: "sound definitions reference containers and streams by hash; YTD Studio preserves them byte-for-byte and does not resolve those hashes (not implemented)"))
            if p.lowercased().contains("dat151") { rep.findings.append(WeaponAudioFinding(path: p, severity: .warning, message: "the iOS port's own notes (v1.4.1) report add-on sounds stopping the game at start ('Failed to find …_game.dat151')")) }
        }
        return rep
    }

    static let audioExtensions: Set<String> = ["awc", "wav", "ogg", "mp3", "rel"]

    /// Finds audio files (and sound-definition files) in a folder, ZIP/OIV package or RPF archive, nested up to
    /// four levels, extracting only those members (and nested containers) into `work`. Encrypted RPF members are listed
    /// as findings by `inspect` callers through `skipped`.
    static func collect(_ url: URL, display: String? = nil, work: URL, depth: Int = 0, skipped: inout [String]) -> [(String, URL)] {
        let fm = FileManager.default
        let name = display ?? url.lastPathComponent
        var out: [(String, URL)] = []
        func wanted(_ p: String) -> Bool { let l = p.lowercased(); return audioExtensions.contains((l as NSString).pathExtension) || l.contains(".dat54") || l.contains(".dat151") }
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return [] }
        if isDir.boolValue {
            for case let f as URL in fm.enumerator(at: url, includingPropertiesForKeys: nil) ?? FileManager.DirectoryEnumerator() {
                let rel = name + "/" + f.path.replacingOccurrences(of: url.path + "/", with: "")
                let ext = f.pathExtension.lowercased()
                if wanted(f.path) { out.append((rel, f)) }
                else if depth < 4, ["zip", "oiv", "rpf"].contains(ext) { out += collect(f, display: rel, work: work, depth: depth + 1, skipped: &skipped) }
            }
            return out
        }
        let ext = url.pathExtension.lowercased()
        if wanted(url.path) { return [(name, url)] }
        guard depth <= 4 else { skipped.append("\(name): nested deeper than 4 levels"); return [] }
        if ext == "zip" || ext == "oiv" {
            guard let z = try? ZipArchiveReader(url: url) else { skipped.append("\(name): not a readable ZIP/OIV"); return [] }
            for e in z.entries where !e.isDirectory && StudioFiles.isSafeRelativePath(e.path) {
                let l = e.path.lowercased(), x = (l as NSString).pathExtension
                guard wanted(l) || ["zip", "oiv", "rpf"].contains(x) else { continue }
                let dst = work.appendingPathComponent(UUID().uuidString).appendingPathComponent((e.path as NSString).lastPathComponent)
                do { try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true); try z.extract(e, to: dst) }
                catch { skipped.append("\(name)/\(e.path): \(error.localizedDescription)"); continue }
                out += wanted(l) ? [(name + "/" + e.path, dst)] : collect(dst, display: name + "/" + e.path, work: work, depth: depth + 1, skipped: &skipped)
            }
        } else if ext == "rpf" {
            guard let ed = try? RPF7ArchiveEditor(url: url, workDirectory: work.appendingPathComponent(UUID().uuidString), allowSwappedMagic: true) else {
                skipped.append("\(name): not an unencrypted RPF7 archive (encrypted archives need the game's keys)"); return []
            }
            defer { ed.cleanup() }
            for n in ed.walk() where n.kind != .directory {
                let l = n.name.lowercased()
                guard wanted(l) || l.hasSuffix(".rpf") else { continue }
                if n.encrypted != 0 { skipped.append("\(name)/\(n.path): encrypted member, not readable"); continue }
                let dst = work.appendingPathComponent(UUID().uuidString).appendingPathComponent(n.name)
                do { try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true); try ed.extract(n, to: dst) }
                catch { skipped.append("\(name)/\(n.path): \(error.localizedDescription)"); continue }
                out += wanted(l) ? [(name + "/" + n.path, dst)] : collect(dst, display: name + "/" + n.path, work: work, depth: depth + 1, skipped: &skipped)
            }
        }
        return out
    }

    static func markdown(_ r: WeaponAudioReport) -> String {
        var s = "# Weapon audio report\n\n| File | Type | Size | Streams | Codecs | Rates | Duration | Decoded PCM |\n|---|---|---|---|---|---|---|---|\n"
        for f in r.files {
            s += "| \(f.path)\(f.weapon ? " 🔫" : "") | \(f.kind) | \(GraphicsBudget.mb(f.bytes)) | \(f.streams) | \(f.codecs.joined(separator: ", ")) | \(f.rates.map(String.init).joined(separator: ", ")) | \(String(format: "%.1f s", f.seconds)) | \(GraphicsBudget.mb(f.decodedBytes)) |\n"
        }
        s += "\n## Findings\n"
        for f in r.findings { s += "- **\(f.severity.rawValue)** \(f.path): \(f.message)\n" }
        s += "\nDecoded PCM is a size estimate (samples × 2 bytes), not a measurement of the game's memory. Nothing here was tested in game.\n"
        return s
    }
}

// MARK: little-endian helpers

extension Data {
    func awc16(_ o: Int) -> UInt16 { UInt16(self[startIndex + o]) | UInt16(self[startIndex + o + 1]) << 8 }
    func awc32(_ o: Int) -> UInt32 { UInt32(awc16(o)) | UInt32(awc16(o + 2)) << 16 }
    mutating func awcPut16(_ v: UInt16) { append(UInt8(v & 0xFF)); append(UInt8(v >> 8)) }
    mutating func awcPut32(_ v: UInt32) { awcPut16(UInt16(v & 0xFFFF)); awcPut16(UInt16(v >> 16)) }
}
