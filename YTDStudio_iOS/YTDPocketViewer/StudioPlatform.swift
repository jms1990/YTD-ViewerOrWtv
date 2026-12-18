import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(os)
import os
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

// Small Foundation-only helpers shared by the processing engines, so the engines compile both in the
// iOS target and in the Linux/macOS swiftc runtime tests (Tests/test_engines_runtime.sh).

enum StudioHash {
    /// Jenkins one-at-a-time hash, exactly as given (no case folding). GTA V asset names are hashed
    /// lowercased (use `YTDDocument.joaat`); metadata (PSO/RBF "meta") type and field names are
    /// hashed case-sensitively (verified against the bundled michael_de_santa.ytyp schema).
    static func joaat(_ value: String) -> UInt32 {
        var hash: UInt32 = 0
        for byte in value.utf8 {
            hash = hash &+ UInt32(byte)
            hash = hash &+ (hash << 10)
            hash ^= hash >> 6
        }
        hash = hash &+ (hash << 3)
        hash ^= hash >> 11
        hash = hash &+ (hash << 15)
        return hash
    }

    static func sha256Hex(_ data: Data) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #else
        var h = PortableSHA256(); h.update(data); return h.hexDigest()
        #endif
    }

    /// Streams the file in 1 MiB chunks; memory use is constant regardless of file size.
    static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        #if canImport(CryptoKit)
        var hasher = SHA256()
        while true {
            let chunk: Data? = try studioAutoreleasepool { try handle.read(upToCount: 1 << 20) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        #else
        var h = PortableSHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { h.update(chunk) }
        return h.hexDigest()
        #endif
    }
}

enum StudioFiles {
    static func size(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? -1
    }

    /// A fresh, empty work directory under the app's temporary directory.
    static func makeWorkDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        ActiveWorkRegistry.shared.add(url)   // storage cleanup never deletes a folder a job is using
        return url
    }

    /// Returns `directory/name`, or `name_2`, `name_3`, ... so an existing file is never overwritten.
    static func uniqueURL(in directory: URL, name: String) -> URL {
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var url = directory.appendingPathComponent(name), i = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = directory.appendingPathComponent(ext.isEmpty ? "\(base)_\(i)" : "\(base)_\(i).\(ext)"); i += 1
        }
        return url
    }

    /// Rejects absolute paths, `..` components and empty components (zip-slip / traversal guard).
    static func isSafeRelativePath(_ path: String) -> Bool {
        let p = path.replacingOccurrences(of: "\\", with: "/")
        guard !p.isEmpty, !p.hasPrefix("/"), !p.contains(":") else { return false }
        let parts = p.split(separator: "/", omittingEmptySubsequences: false)
        return !parts.contains { $0 == ".." } && !parts.dropLast().contains { $0.isEmpty }
    }
}

/// Process-wide memory facts used to choose safe limits. Values come from the OS, nothing is invented.
enum StudioMemory {
    static var physicalBytes: UInt64 { ProcessInfo.processInfo.physicalMemory }

    private static let peakLock = NSLock()
    private static var sampledPeakResident: UInt64 = 0

    /// Current resident footprint of this process, when the Darwin task API is available.
    static var currentResidentBytes: UInt64? {
        #if canImport(Darwin)
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size) / 4
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        let bytes = UInt64(info.resident_size)
        peakLock.lock()
        sampledPeakResident = max(sampledPeakResident, bytes)
        peakLock.unlock()
        return bytes
        #else
        return nil
        #endif
    }

    /// Highest resident footprint sampled by YTD Studio during this process lifetime (not kernel-recorded peak).
    static var sampledPeakResidentBytes: UInt64 {
        _ = currentResidentBytes
        peakLock.lock()
        defer { peakLock.unlock() }
        return sampledPeakResident
    }

    /// Additional bytes this process can currently allocate before reaching its OS process limit.
    /// This is not system-wide free RAM, another process's footprint, or the game's GPU allocation.
    static var availableProcessBytes: UInt64? {
        #if os(iOS)
        let value = os_proc_available_memory()
        return value > 0 ? UInt64(value) : nil
        #else
        return nil
        #endif
    }

    /// Dynamic reserve: 6% of physical RAM, bounded to avoid a universal fixed threshold.
    /// It is a conservative application policy, not an iOS jetsam guarantee.
    static var safetyReserveBytes: UInt64 {
        min(UInt64(768 << 20), max(UInt64(192 << 20), physicalBytes / 16))
    }

    static func safeAdditionalWorkBytes(reserveBytes: UInt64? = nil) -> UInt64? {
        guard let available = availableProcessBytes else { return nil }
        let reserve = reserveBytes ?? safetyReserveBytes
        return available > reserve ? available - reserve : 0
    }

    /// Largest individual resource allowed to inflate fully in RAM; adapts to live headroom.
    static var maxInMemoryResourceBytes: Int {
        let physicalCap = max(UInt64(4 << 20), min(UInt64(128 << 20), physicalBytes / 48))
        guard let available = safeAdditionalWorkBytes() else {
            #if os(iOS)
            // On iOS, if the process-headroom API is unavailable, stay deliberately small.
            return Int(min(UInt64(16 << 20), physicalCap))
            #else
            // Desktop/Linux engine tests are not running under the iOS app limit. Keep a bounded
            // 64 MiB cap so realistic synthetic resource fixtures can exercise the real parser.
            return Int(min(UInt64(64 << 20), physicalCap))
            #endif
        }
        return Int(min(physicalCap, max(UInt64(1 << 20), available / 8)))
    }

    /// Chunk sizes shrink under pressure; archive/file paths should stream rather than aggregate chunks.
    static var ioChunkBytes: Int {
        guard let available = safeAdditionalWorkBytes() else { return 64 << 10 }
        if available < 24 << 20 { return 32 << 10 }
        if available < 64 << 20 { return 64 << 10 }
        if available < 192 << 20 { return 256 << 10 }
        return 1 << 20
    }

    static var shouldDeferHeavyWork: Bool {
        guard let available = availableProcessBytes else { return false }
        return available <= safetyReserveBytes
    }

    static var pressureDescription: String {
        guard availableProcessBytes != nil else { return "Unavailable" }
        let remaining = safeAdditionalWorkBytes() ?? 0
        if remaining == 0 { return "Critical" }
        if remaining < 32 << 20 { return "Low" }
        if remaining < 128 << 20 { return "Caution" }
        return "Normal"
    }

    /// Fails safely before expensive work when iOS reports that the process is at its reserve.
    /// If the API is unavailable, callers continue with conservative per-resource limits instead.
    static func requireHeadroom(for stage: String) throws {
        // Sample resident footprint at each operation boundary so the displayed peak reflects real work.
        _ = currentResidentBytes
        guard let available = availableProcessBytes else { return }
        guard available > safetyReserveBytes else {
            let availableMB = available / (1 << 20)
            let reserveMB = safetyReserveBytes / (1 << 20)
            throw YTDError("YTD Studio paused before \(stage): iOS reports only \(availableMB) MB of process headroom, below the adaptive \(reserveMB) MB safety reserve. Close other apps or wait for memory pressure to clear, then retry. Your source files were not changed.")
        }
    }
}

/// `autoreleasepool` only exists where the Objective-C runtime does; elsewhere it is a no-op.
@inline(__always)
func studioAutoreleasepool<T>(_ body: () throws -> T) rethrows -> T {
    #if canImport(ObjectiveC)
    return try autoreleasepool(invoking: body)
    #else
    return try body()
    #endif
}

#if !canImport(CryptoKit)
/// FIPS 180-4 SHA-256, used only where CryptoKit is unavailable (Linux test builds).
struct PortableSHA256 {
    private var h: [UInt32] = [0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab, 0x5be0cd19]
    private var buffer = [UInt8]()
    private var length: UInt64 = 0
    private static let k: [UInt32] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
        0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
        0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
        0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
        0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
        0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
        0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2]

    mutating func update(_ data: Data) {
        length &+= UInt64(data.count)
        buffer.append(contentsOf: data)
        var offset = 0
        while buffer.count - offset >= 64 { block(buffer, offset); offset += 64 }
        buffer.removeFirst(offset)
    }

    private func rotr(_ x: UInt32, _ n: UInt32) -> UInt32 { (x >> n) | (x << (32 - n)) }

    private mutating func block(_ b: [UInt8], _ o: Int) {
        var w = [UInt32](repeating: 0, count: 64)
        for i in 0..<16 {
            let p = o + i * 4
            w[i] = UInt32(b[p]) << 24 | UInt32(b[p + 1]) << 16 | UInt32(b[p + 2]) << 8 | UInt32(b[p + 3])
        }
        for i in 16..<64 {
            let s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >> 3)
            let s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >> 10)
            w[i] = w[i - 16] &+ s0 &+ w[i - 7] &+ s1
        }
        var a = h[0], bb = h[1], c = h[2], d = h[3], e = h[4], f = h[5], g = h[6], hh = h[7]
        for i in 0..<64 {
            let s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25)
            let ch = (e & f) ^ (~e & g)
            let t1 = hh &+ s1 &+ ch &+ Self.k[i] &+ w[i]
            let s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22)
            let maj = (a & bb) ^ (a & c) ^ (bb & c)
            let t2 = s0 &+ maj
            hh = g; g = f; f = e; e = d &+ t1; d = c; c = bb; bb = a; a = t1 &+ t2
        }
        h[0] &+= a; h[1] &+= bb; h[2] &+= c; h[3] &+= d; h[4] &+= e; h[5] &+= f; h[6] &+= g; h[7] &+= hh
    }

    mutating func hexDigest() -> String {
        let bits = length &* 8
        var tail = buffer + [0x80]
        while tail.count % 64 != 56 { tail.append(0) }
        for i in (0..<8).reversed() { tail.append(UInt8((bits >> UInt64(i * 8)) & 0xFF)) }
        var o = 0
        while o < tail.count { block(tail, o); o += 64 }
        return h.map { String(format: "%08x", $0) }.joined()
    }
}
#endif

/// Thread-safe cancellation flag shared between a UI task and an engine.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock(); private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

struct EngineError: LocalizedError { let message: String; init(_ m: String) { message = m }; var errorDescription: String? { message } }

#if !canImport(UIKit) && !canImport(AppKit)
/// Security-scoped URLs only exist on Apple platforms; Linux test builds treat every URL as accessible.
extension URL {
    func startAccessingSecurityScopedResource() -> Bool { false }
    func stopAccessingSecurityScopedResource() {}
}
#endif

/// Folders a running job is using: cleanup never deletes them.
final class ActiveWorkRegistry: @unchecked Sendable {
    static let shared = ActiveWorkRegistry()
    private let lock = NSLock()
    private var paths = Set<String>()
    func add(_ url: URL) { lock.lock(); paths.insert(url.standardizedFileURL.path); lock.unlock() }
    func remove(_ url: URL) { lock.lock(); paths.remove(url.standardizedFileURL.path); lock.unlock() }
    func contains(_ url: URL) -> Bool { lock.lock(); defer { lock.unlock() }; return paths.contains(url.standardizedFileURL.path) }
}

