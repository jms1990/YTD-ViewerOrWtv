import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if os(iOS)
import os
#endif

// MARK: - Memory measurements (YTD Studio's own process only)
//
// What each figure is, and where it comes from:
//   * physicalRAM          ProcessInfo.physicalMemory: the device's RAM. NOT what the app may use.
//   * availableToProcess   iOS: os_proc_available_memory() — how much more THIS process can allocate before iOS
//                          terminates it (jetsam per-process limit). Not available on other platforms (nil).
//   * footprint            Darwin: task_info(TASK_VM_INFO).phys_footprint — the figure jetsam compares with the
//                          limit (dirty + compressed memory, incl. IOKit/GPU memory charged to the process).
//                          Linux (tests): VmRSS from /proc/self/status, labelled as such.
//   * kernelPeak           Darwin: ledger_phys_footprint_peak — the process's peak footprint since launch.
// Never measured here: another app's memory (the GTA V port runs in its own sandbox), GPU memory of another
// process, or system-wide free memory (iOS gives apps no supported API for it; the pressure source below only
// reports that the system is under pressure).

struct MemorySnapshot: Codable, Equatable {
    var physicalRAM: UInt64
    var availableToProcess: UInt64?
    var footprint: UInt64?
    var kernelPeak: UInt64?
    var source: String
    var date = Date()
    /// The per-process limit implied by the two measurements (footprint + what is still available).
    var impliedLimit: UInt64? {
        guard let a = availableToProcess, let f = footprint else { return nil }
        return a + f
    }
}

enum MemoryProbe {
    static func snapshot() -> MemorySnapshot {
        var s = MemorySnapshot(physicalRAM: ProcessInfo.processInfo.physicalMemory, source: "")
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        if kr == KERN_SUCCESS {
            s.footprint = info.phys_footprint
            // The peak field exists only in newer revisions of the structure: use it only when the kernel filled it.
            if let off = MemoryLayout<task_vm_info_data_t>.offset(of: \task_vm_info_data_t.ledger_phys_footprint_peak),
               Int(count) * MemoryLayout<integer_t>.size >= off + 8 { s.kernelPeak = UInt64(info.ledger_phys_footprint_peak) }
            s.source = "task_info phys_footprint"
        }
        #else
        if let status = try? String(contentsOfFile: "/proc/self/status", encoding: .utf8) {
            func kb(_ key: String) -> UInt64? {
                guard let line = status.split(separator: "\n").first(where: { $0.hasPrefix(key + ":") }) else { return nil }
                return line.split(separator: " ").compactMap { UInt64($0) }.first.map { $0 * 1024 }
            }
            s.footprint = kb("VmRSS"); s.kernelPeak = kb("VmHWM")
            s.source = "Linux VmRSS (resident set, not a jetsam footprint)"
        }
        #endif
        #if os(iOS)
        let a = os_proc_available_memory()
        if a > 0 { s.availableToProcess = UInt64(a); s.source += " + os_proc_available_memory" }
        #endif
        return s
    }
}

// MARK: - States and decisions

enum MemoryState: String, Codable, CaseIterable {
    case normal = "Normal", caution = "Caution", low = "Low memory", critical = "Critical memory",
         safePause = "Safe pause", recovery = "Recovery"
    /// Work allowed in this state.
    var concurrency: Int {
        switch self { case .normal: return 2; case .caution, .recovery, .low: return 1; case .critical, .safePause: return 0 }
    }
    /// Bounded buffer size for streaming work.
    var chunkBytes: Int {
        switch self { case .normal: return 8 << 20; case .caution, .recovery: return 4 << 20; case .low: return 1 << 20; case .critical, .safePause: return 256 << 10 }
    }
}

/// Starting values, adjustable in Settings. They are hypotheses to calibrate on devices (the diagnostics journal
/// records footprint and availability at every stage), not universal limits: the headroom scales with the
/// limit iOS gives this process on this device instead of a fixed figure such as 600 MB.
struct MemoryPolicy: Codable, Equatable {
    /// Share of the per-process limit kept free.
    var headroomFraction = 0.15
    /// Never less than this, in MB (small limits still keep room for the system's own allocations in the app).
    var minimumHeadroomMB = 150
    /// Availability above this share of the limit (after headroom) is Normal; below `lowShare` is Low.
    var cautionShare = 0.35
    var lowShare = 0.15
    static let key = "memory.policy"
    static func current(_ d: UserDefaults = .standard) -> MemoryPolicy {
        guard let data = d.data(forKey: key), let p = try? JSONDecoder().decode(MemoryPolicy.self, from: data) else { return MemoryPolicy() }
        return p
    }
    func save(_ d: UserDefaults = .standard) { if let data = try? JSONEncoder().encode(self) { d.set(data, forKey: Self.key) } }

    func headroom(limit: UInt64) -> UInt64 { max(UInt64(minimumHeadroomMB) << 20, UInt64(Double(limit) * headroomFraction)) }
}

/// Memory an operation needs on top of what the app already uses: estimated from sizes before it starts.
struct OperationEstimate: Equatable {
    var label: String
    /// Peak extra bytes if done in one piece.
    var peakBytes: UInt64
    /// Can run in bounded chunks (then `chunkPeak` per chunk is what matters).
    var chunked = false
    var chunkPeak: UInt64 = 0

    /// Decoding one texture: decoded RGBA of the top level + the mip chain (×4/3) + a conversion copy + the output.
    static func texture(width: Int, height: Int, storedBytes: Int) -> OperationEstimate {
        let rgba = UInt64(max(1, width)) * UInt64(max(1, height)) * 4
        return OperationEstimate(label: "texture \(width)×\(height)", peakBytes: rgba * 4 / 3 + rgba + UInt64(storedBytes) * 2)
    }
    /// Opening a resource: the stored file is mapped (clean pages, not footprint); the inflated resource is held.
    static func resource(inflatedBytes: Int) -> OperationEstimate {
        OperationEstimate(label: "resource", peakBytes: UInt64(max(0, inflatedBytes)) * 2)
    }
    /// Extracting or copying a member with a bounded buffer: only the buffer is in memory.
    static func streamed(_ label: String, chunk: Int) -> OperationEstimate {
        OperationEstimate(label: label, peakBytes: UInt64(chunk) * 2, chunked: true, chunkPeak: UInt64(chunk) * 2)
    }
    /// A ZIP member: members up to 64 MB are deflated in memory (input mapped + compressed output); larger ones stream.
    static func zipMember(bytes: Int64) -> OperationEstimate {
        bytes <= 64 << 20 ? OperationEstimate(label: "zip member", peakBytes: UInt64(max(0, bytes)) + 1 << 20)
                          : streamed("zip member (stored, streamed)", chunk: 1 << 20)
    }
}

enum Admission: Equatable {
    case proceed(concurrency: Int, chunkBytes: Int)
    case wait(String)
    case refuse(String)
}

// MARK: - Governor

/// Decides how much work may run from YTD Studio's own measured memory, pauses work when the process is close to
/// its limit, releases caches on memory warnings and records peaks for diagnostics. Thread-safe.
final class MemoryGovernor: @unchecked Sendable {
    static let shared = MemoryGovernor()

    private let lock = NSLock()
    private var sampler: () -> MemorySnapshot
    private var _policy: MemoryPolicy
    var policy: MemoryPolicy {
        get { lock.lock(); defer { lock.unlock() }; return _policy }
        set { lock.lock(); _policy = newValue; lock.unlock() }
    }
    private(set) var lastSnapshot: MemorySnapshot?
    private(set) var peakFootprint: UInt64 = 0
    private(set) var warnings = 0
    private var lastWarning: Date?
    private var purgers: [String: () -> Void] = [:]
    private var running = 0
    #if canImport(Darwin)
    private var pressureSource: DispatchSourceMemoryPressure?
    #endif

    init(policy: MemoryPolicy = .current(), sampler: @escaping () -> MemorySnapshot = MemoryProbe.snapshot) {
        self._policy = policy; self.sampler = sampler
    }

    /// Listens for the system's memory-pressure events (Dispatch). The app also forwards UIKit memory warnings.
    func startMonitoring() {
        #if canImport(Darwin)
        lock.lock(); defer { lock.unlock() }
        guard pressureSource == nil else { return }
        let src = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        src.setEventHandler { [weak self] in self?.noteMemoryWarning(source: src.data.contains(.critical) ? "system pressure: critical" : "system pressure: warning") }
        src.resume()
        pressureSource = src
        #endif
    }

    func setSampler(_ s: @escaping () -> MemorySnapshot) { lock.lock(); sampler = s; lock.unlock() }

    @discardableResult
    func sample() -> MemorySnapshot {
        lock.lock(); let s = sampler(); lastSnapshot = s
        peakFootprint = max(peakFootprint, s.footprint ?? 0, s.kernelPeak ?? 0)
        lock.unlock()
        return s
    }

    /// Registers a cache that can be emptied under pressure (thumbnails, decoded previews…).
    func registerPurger(_ name: String, _ purge: @escaping () -> Void) { lock.lock(); purgers[name] = purge; lock.unlock() }
    func unregisterPurger(_ name: String) { lock.lock(); purgers[name] = nil; lock.unlock() }

    func purgeCaches() {
        lock.lock(); let all = Array(purgers.values); lock.unlock()
        all.forEach { $0() }
    }

    func noteMemoryWarning(source: String = "memory warning") {
        lock.lock(); warnings += 1; lastWarning = Date(); lock.unlock()
        purgeCaches()
        let s = sample()
        StudioDiagnostics.shared.record(.memoryWarning, detail: source, snapshot: s)
    }

    /// How long work waits in safe pause before stopping safely (originals untouched).
    var pauseTimeout: TimeInterval = 60

    /// Recovery lasts this long after a warning: work runs one at a time with smaller chunks.
    var recoveryInterval: TimeInterval = 20

    func state(for s: MemorySnapshot, now: Date = Date()) -> MemoryState {
        guard let available = s.availableToProcess, let limit = s.impliedLimit, limit > 0 else {
            // Not measurable (not iOS): only warnings can change the state.
            if let w = lastWarning, now.timeIntervalSince(w) < recoveryInterval { return .recovery }
            return .normal
        }
        let head = policy.headroom(limit: limit)
        if available <= head / 2 { return .critical }
        let usable = available > head ? available - head : 0
        let share = Double(usable) / Double(limit)
        let base: MemoryState = share >= policy.cautionShare ? .normal : (share >= policy.lowShare ? .caution : (usable > 0 ? .low : .critical))
        if let w = lastWarning, now.timeIntervalSince(w) < recoveryInterval, base == .normal { return .recovery }
        return base
    }

    var currentState: MemoryState { state(for: sample()) }

    /// What `op` may do now. Refuses only when the operation cannot fit even with the app otherwise idle.
    func admit(_ op: OperationEstimate) -> Admission {
        let s = sample()
        let st = state(for: s)
        guard let available = s.availableToProcess, let limit = s.impliedLimit else {
            return .proceed(concurrency: max(1, st.concurrency), chunkBytes: st.chunkBytes)
        }
        let head = policy.headroom(limit: limit)
        let need = op.chunked ? op.chunkPeak : op.peakBytes
        if need + head > limit { return .refuse("\(op.label) needs about \(Self.mb(need)) but this device lets YTD Studio use about \(Self.mb(limit)) in total (keeping \(Self.mb(head)) free).") }
        if available < need + head || st == .critical || st == .safePause {
            return .wait("\(op.label) needs about \(Self.mb(need)); \(Self.mb(available)) is available and \(Self.mb(head)) is kept free.")
        }
        return .proceed(concurrency: max(1, st.concurrency), chunkBytes: st.chunkBytes)
    }

    /// Blocks (off the main thread) until `op` fits: purges caches first, then waits in Safe pause, sampling every
    /// `interval`. Throws on cancel, when the operation can never fit, or after `timeout` (nothing is discarded:
    /// the caller stops with the original untouched).
    @discardableResult
    func waitUntilAdmitted(_ op: OperationEstimate, cancel: CancelFlag = CancelFlag(), timeout: TimeInterval? = nil,
                           interval: TimeInterval = 0.25, onPause: (String) -> Void = { _ in }) throws -> (concurrency: Int, chunkBytes: Int) {
        var purged = false
        let start = Date(), timeout = timeout ?? pauseTimeout
        while true {
            switch admit(op) {
            case .proceed(let c, let chunk): return (c, chunk)
            case .refuse(let why):
                StudioDiagnostics.shared.record(.refused, detail: why, snapshot: lastSnapshot)
                throw YTDError("Not enough memory: \(why)")
            case .wait(let why):
                if !purged { purged = true; purgeCaches(); continue }
                if cancel.isSet { throw ZipError.cancelled }
                if Date().timeIntervalSince(start) > timeout {
                    StudioDiagnostics.shared.record(.refused, detail: "timed out in safe pause: " + why, snapshot: lastSnapshot)
                    throw YTDError("Paused for \(Int(timeout)) s waiting for memory and stopped safely: \(why) Close other apps and try again.")
                }
                onPause("Safe pause — waiting for memory: " + why)
                Thread.sleep(forTimeInterval: interval)
            }
        }
    }

    /// Counts running jobs, so concurrent work never silently multiplies memory.
    func beginJob() -> Int { lock.lock(); running += 1; let n = running; lock.unlock(); return n }
    func endJob() { lock.lock(); running = max(0, running - 1); lock.unlock() }
    var runningJobs: Int { lock.lock(); defer { lock.unlock() }; return running }

    static func mb(_ b: UInt64) -> String { String(format: "%.0f MB", Double(b) / 1_048_576) }
}

// MARK: - Diagnostics journal

/// Append-only journal of stages, memory, exports and warnings (JSON lines). Written with plain write() calls,
/// so the lines already written survive if iOS terminates the app; on the next launch the previous run is
/// summarised from it. Kept under 2 MB (older half dropped).
final class StudioDiagnostics: @unchecked Sendable {
    enum Kind: String, Codable { case launch, background, foreground, stageBegin, stageEnd, memoryWarning, refused, exportBegin, exportWritten, exportVerified, exportFailed, exportCancelled, cleanup, note }
    struct Entry: Codable, Equatable {
        var t: Date
        var kind: Kind
        var stage: String?
        var detail: String?
        var footprint: UInt64?
        var available: UInt64?
        var peak: UInt64?
        var bytes: Int64?
        var tempBytes: Int64?
        var jobs: Int?
    }

    static let shared = StudioDiagnostics(url: StudioDiagnostics.defaultURL)
    static var defaultURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YTDStudio/Diagnostics/journal.jsonl")
    }

    let url: URL
    private let lock = NSLock()
    private let enc: JSONEncoder = { let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; return e }()
    static let dec: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
    var maxBytes: Int64 = 2 << 20

    init(url: URL) { self.url = url }

    func record(_ kind: Kind, stage: String? = nil, detail: String? = nil, snapshot: MemorySnapshot? = nil, bytes: Int64? = nil, tempBytes: Int64? = nil) {
        let s = snapshot ?? MemoryGovernor.shared.lastSnapshot
        let e = Entry(t: Date(), kind: kind, stage: stage, detail: detail, footprint: s?.footprint, available: s?.availableToProcess,
                      peak: max(MemoryGovernor.shared.peakFootprint, s?.kernelPeak ?? 0), bytes: bytes, tempBytes: tempBytes, jobs: MemoryGovernor.shared.runningJobs)
        guard var line = try? enc.encode(e) else { return }
        line.append(0x0A)
        lock.lock(); defer { lock.unlock() }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil) }
        if StudioFiles.size(url) > maxBytes, let all = try? Data(contentsOf: url) {
            let keep = all.suffix(all.count / 2)
            let cut = keep.firstIndex(of: 0x0A).map { keep.index(after: $0) } ?? keep.startIndex
            try? Data(keep[cut...]).write(to: url, options: .atomic)
        }
        guard let h = try? FileHandle(forWritingTo: url) else { return }
        defer { try? h.close() }
        _ = try? h.seekToEnd()
        try? h.write(contentsOf: line)
    }

    func entries() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        guard let data = try? Data(contentsOf: url) else { return [] }
        return data.split(separator: 0x0A).compactMap { try? Self.dec.decode(Entry.self, from: Data($0)) }
    }

    /// What the journal shows about how the run before the latest launch ended. Never a guessed cause: an open
    /// stage with very little memory left is "consistent with" a memory termination; a crash report decides.
    struct PreviousRun: Equatable {
        var endedCleanly: Bool
        var openStage: String?
        var lastFootprint: UInt64?
        var lastAvailable: UInt64?
        var peak: UInt64?
        var warnings: Int
        var unfinishedExport: String?
        var summary: String
    }

    func previousRun() -> PreviousRun? {
        let all = entries()
        let launches = all.indices.filter { all[$0].kind == .launch }
        guard let lastLaunch = launches.last, let prev = launches.dropLast().last else { return nil }
        return Self.summarise(Array(all[prev..<lastLaunch]))
    }

    static func summarise(_ run: [Entry]) -> PreviousRun {
        var open: [String: Entry] = [:]
        var export: String?
        var warnings = 0
        var last: Entry?
        for e in run {
            switch e.kind {
            case .stageBegin: if let s = e.stage { open[s] = e }
            case .stageEnd: if let s = e.stage { open[s] = nil }
            case .exportBegin: export = e.detail
            case .exportVerified, .exportFailed, .exportCancelled: export = nil
            case .memoryWarning: warnings += 1
            default: break
            }
            if e.footprint != nil { last = e }
        }
        let lastKind = run.last?.kind
        let openStage = open.values.sorted { $0.t < $1.t }.last?.stage
        let clean = openStage == nil && export == nil
        var s: String
        if clean {
            s = lastKind == .background ? "The previous run ended while YTD Studio was in the background with no work running (iOS may close background apps; that isn't a crash)."
                                        : "The previous run had no unfinished work when it ended."
        } else {
            s = "The previous run ended during \(openStage.map { "“\($0)”" } ?? "an export")"
            if let f = last?.footprint { s += "; last recorded footprint \(MemoryGovernor.mb(f))" }
            if let a = last?.available { s += ", \(MemoryGovernor.mb(a)) still available" }
            if let a = last?.available, let f = last?.footprint, a + f > 0, Double(a) / Double(a + f) < 0.1 {
                s += ". Very little memory was left, which is consistent with iOS ending the app for memory (jetsam). Import a JetsamEvent report (Settings › Privacy & Security › Analytics Data) to confirm."
            } else {
                s += ". The journal alone doesn't show why. Import the crash or JetsamEvent report to find out."
            }
        }
        if warnings > 0 { s += " \(warnings) memory warning(s) were received." }
        return PreviousRun(endedCleanly: clean, openStage: openStage, lastFootprint: last?.footprint, lastAvailable: last?.available,
                           peak: run.compactMap(\.peak).max(), warnings: warnings, unfinishedExport: export, summary: s)
    }

    /// Plain-text report the user can export.
    func report() -> String {
        let f = ISO8601DateFormatter()
        var s = "YTD Studio diagnostics\n"
        if let p = previousRun() { s += "\nPrevious run: \(p.summary)\n" }
        let snap = MemoryGovernor.shared.lastSnapshot ?? MemoryGovernor.shared.sample()
        s += "\nNow: footprint \(snap.footprint.map(MemoryGovernor.mb) ?? "not measured"), available \(snap.availableToProcess.map(MemoryGovernor.mb) ?? "not measured"), RAM \(MemoryGovernor.mb(snap.physicalRAM)), peak \(MemoryGovernor.mb(MemoryGovernor.shared.peakFootprint)) (\(snap.source))\n\n"
        for e in entries().suffix(400) {
            s += "\(f.string(from: e.t)) \(e.kind.rawValue)"
            if let st = e.stage { s += " [\(st)]" }
            if let d = e.detail { s += " \(d)" }
            if let fp = e.footprint { s += " fp=\(MemoryGovernor.mb(fp))" }
            if let a = e.available { s += " avail=\(MemoryGovernor.mb(a))" }
            if let b = e.bytes { s += " bytes=\(b)" }
            if let t = e.tempBytes { s += " temp=\(t)" }
            if let j = e.jobs, j > 0 { s += " jobs=\(j)" }
            s += "\n"
        }
        return s
    }
}

// MARK: - Shared job runner

/// The one way screens run heavy work: counts the job, journals every stage with memory figures, waits in safe
/// pause when memory is short, and records the peak. Stages are reported when they start (never estimated).
final class StudioJob: @unchecked Sendable {
    let name: String
    let cancel: CancelFlag
    private let governor: MemoryGovernor
    private let onStage: (String) -> Void
    private(set) var stage: String?
    private(set) var startPeak: UInt64

    init(_ name: String, cancel: CancelFlag = CancelFlag(), governor: MemoryGovernor = .shared, onStage: @escaping (String) -> Void = { _ in }) {
        self.name = name; self.cancel = cancel; self.governor = governor; self.onStage = onStage
        _ = governor.beginJob()
        startPeak = governor.sample().footprint ?? 0
    }

    func begin(_ stage: String, estimate: OperationEstimate? = nil) throws {
        end()
        if let estimate { _ = try governor.waitUntilAdmitted(estimate, cancel: cancel, onPause: onStage) }
        self.stage = stage
        onStage(stage)
        StudioDiagnostics.shared.record(.stageBegin, stage: "\(name): \(stage)", detail: estimate.map { "needs ~\(MemoryGovernor.mb($0.chunked ? $0.chunkPeak : $0.peakBytes))" }, snapshot: governor.sample())
    }

    func end() {
        guard let s = stage else { return }
        StudioDiagnostics.shared.record(.stageEnd, stage: "\(name): \(s)", snapshot: governor.sample())
        stage = nil
    }

    /// Peak footprint seen while the job ran (nil when not measurable).
    var peak: UInt64? { governor.peakFootprint > 0 ? governor.peakFootprint : nil }

    func finish() { end(); governor.endJob() }
    deinit { if stage != nil { end() } }
}

// MARK: - Crash / jetsam report reader

/// Reads iOS analytics reports (.ips): JetsamEvent (bug_type 298) and crash reports (bug_type 309, and the older
/// text format). Only states what the report says.
struct CrashReportAnalysis: Equatable {
    enum Kind: String { case jetsam = "Memory termination (jetsam)", swiftTrap = "Swift runtime trap", badAccess = "Invalid memory access",
                        watchdog = "Watchdog (main thread blocked too long)", killed = "Killed by the system", crash = "Crash", unknown = "Unrecognised report" }
    var kind: Kind
    var process: String?
    var reason: String?
    var footprintBytes: UInt64?
    var largestProcess: String?
    var summary: String
}

enum CrashReportParser {
    static func parse(_ text: String, appProcess: String = "YTDPocketViewer") -> CrashReportAnalysis {
        let lines = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
        var header: [String: Any] = [:], body: [String: Any] = [:]
        if let first = lines.first, let h = try? JSONSerialization.jsonObject(with: Data(first.utf8)) as? [String: Any] { header = h }
        if lines.count > 1, let b = try? JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any] { body = b }
        let bugType = (header["bug_type"] as? String) ?? (header["bug_type"] as? Int).map(String.init) ?? (body["bug_type"] as? String)
        if bugType == "298" || body["largestProcess"] != nil {
            let procs = body["processes"] as? [[String: Any]] ?? []
            let page = (body["pageSize"] as? NSNumber)?.uint64Value ?? ((body["memoryStatus"] as? [String: Any])?["pageSize"] as? NSNumber)?.uint64Value ?? 16384
            let killed = procs.filter { $0["reason"] != nil }
            let mine = killed.first { ($0["name"] as? String) == appProcess } ?? killed.first
            let name = mine?["name"] as? String, reason = mine?["reason"] as? String
            let rpages = (mine?["rpages"] as? NSNumber)?.uint64Value
            let fp = rpages.map { $0 * page }
            let largest = body["largestProcess"] as? String
            var s = name.map { "iOS ended \($0)" } ?? "iOS ended a process"
            switch reason {
            case "per-process-limit"?: s += " because it went over its own memory limit (per-process-limit)"
            case "vm-pageshortage"?: s += " because the whole system was short of memory (vm-pageshortage); largest process: \(largest ?? "unknown")"
            case "highwater"?: s += " while it was in the background over its high-water mark (highwater)"
            case let r?: s += " (reason: \(r))"
            case nil: s = "Jetsam report: no process is marked as killed" + (largest.map { "; largest process \($0)" } ?? "")
            }
            if let fp { s += "; it was using \(MemoryGovernor.mb(fp))" }
            return CrashReportAnalysis(kind: .jetsam, process: name, reason: reason, footprintBytes: fp, largestProcess: largest, summary: s + ".")
        }
        // Crash report: JSON body (bug_type 309) or legacy text.
        var type: String?, signal: String?, termination: String?, proc = body["procName"] as? String ?? header["app_name"] as? String
        if let ex = body["exception"] as? [String: Any] { type = ex["type"] as? String; signal = ex["signal"] as? String }
        if let t = body["termination"] as? [String: Any] {
            termination = [t["namespace"] as? String, (t["code"] as? NSNumber).map { String(format: "0x%llx", $0.uint64Value) }, t["indicator"] as? String].compactMap { $0 }.joined(separator: " ")
        }
        if type == nil, let r = text.range(of: "Exception Type:") {
            type = text[r.upperBound...].split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) ?? "" }
            if let rr = text.range(of: "Termination Reason:") { termination = text[rr.upperBound...].split(separator: "\n").first.map { $0.trimmingCharacters(in: .whitespaces) } }
            if proc == nil, let pr = text.range(of: "Process:") { proc = text[pr.upperBound...].split(separator: "\n").first?.trimmingCharacters(in: .whitespaces).split(separator: " ").first.map(String.init) }
        }
        guard let type else {
            return CrashReportAnalysis(kind: .unknown, process: proc, summary: "This isn't a crash or JetsamEvent report YTD Studio can read.")
        }
        let term = termination ?? ""
        let kind: CrashReportAnalysis.Kind
        if term.lowercased().contains("8badf00d") { kind = .watchdog }
        else if type.contains("EXC_BREAKPOINT") || signal == "SIGTRAP" { kind = .swiftTrap }
        else if type.contains("EXC_BAD_ACCESS") { kind = .badAccess }
        else if type.contains("EXC_CRASH") && (signal == "SIGKILL" || term.contains("SIGKILL")) { kind = .killed }
        else { kind = .crash }
        var s = "\(proc ?? "The app"): \(type)\(signal.map { " (\($0))" } ?? "")"
        if !term.isEmpty { s += ", termination \(term)" }
        switch kind {
        case .swiftTrap: s += ". A Swift runtime check failed (for example a force-unwrap, an index out of range or a precondition) — this is a code bug, not memory."
        case .badAccess: s += ". Invalid memory access — a code bug, not a memory limit."
        case .watchdog: s += ". iOS ended the app because the main thread was blocked too long."
        case .killed: s += ". The system killed the process; the termination reason above says why."
        default: s += "."
        }
        return CrashReportAnalysis(kind: kind, process: proc, reason: termination, summary: s)
    }
}
