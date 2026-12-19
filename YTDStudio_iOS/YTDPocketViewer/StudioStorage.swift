import Foundation

// MARK: - Storage: what YTD Studio keeps on the iPhone, and for how long
//
// Locations (all inside the app's sandbox; nothing outside it is ever deleted):
//   Application Support/YTDStudio/Projects/<id>/original   imported mods copied by the Mod Optimizer
//   Application Support/YTDStudio/Projects/<id>/optimized  its optimised output (an export awaiting action)
//   Application Support/YTDStudio/Inbox/<id>/               single files staged by the analyzer / Mod Lab / viewer
//   Application Support/YTDStudio/Exports/<id>/            finished exports waiting to be saved to Files
//   tmp/                                                   scratch work folders (extraction, profiling, rebuilds)
// Rules:
//   * The user's own file in Files is never touched: imports are copies.
//   * Scratch folders are deleted when a job ends; leftovers from a crash are deleted at the next launch.
//   * An export is never deleted automatically before it was saved; after a save it is removed only when the
//     storage policy says so.
//   * Imported copies are kept only when the policy (or the user's explicit answer) says to keep them.

enum StoragePolicy: Int, CaseIterable, Identifiable, Codable {
    case temporaryOnly = 0, keepImports, keepExportsOnly, askEachTime
    var id: Int { rawValue }
    static let key = "storage.policy"

    var title: String {
        switch self {
        case .temporaryOnly: return "Temporary processing only"
        case .keepImports: return "Keep imported mods until I delete them"
        case .keepExportsOnly: return "Keep optimised exports only"
        case .askEachTime: return "Ask before keeping any mod"
        }
    }
    var explanation: String {
        switch self {
        case .temporaryOnly: return "Imported copies are deleted when you leave the screen. An export stays until you save it to Files, then it is deleted."
        case .keepImports: return "Imported copies and exports stay in the app until you delete them in the Storage Manager."
        case .keepExportsOnly: return "Imported copies are deleted when you leave the screen; exports stay until you delete them."
        case .askEachTime: return "When you leave a screen holding an imported mod, you are asked whether to keep it."
        }
    }
    var keepsImports: Bool { self == .keepImports }
    var deletesExportAfterSave: Bool { self == .temporaryOnly }

    static func current(_ d: UserDefaults = .standard) -> StoragePolicy {
        StoragePolicy(rawValue: d.integer(forKey: key)) ?? .temporaryOnly
    }
}

struct StorageItem: Identifiable, Hashable {
    enum Kind: String, CaseIterable {
        case importedMod = "Imported mods", export = "Optimised exports awaiting action",
             staged = "Staged single files", temporary = "Temporary processing files", other = "Other app data"
    }
    var id: String { url.path }
    let kind: Kind
    let name: String
    let url: URL
    let bytes: Int64
    let fileCount: Int
    let modified: Date
    /// Mod Optimizer project the item belongs to.
    var projectID: UUID? = nil
    /// A running job or an open screen is using it: it can't be deleted.
    var inUse = false
    /// The single file a one-file folder holds (staged files and exports live in their own folder).
    var primaryFile: URL? = nil
    var isFolder: Bool { primaryFile == nil && fileCount != 1 || (primaryFile == nil && url.hasDirectoryPath) }
    /// "YTD", "OIV", "ZIP", "RPF"…, or "Folder".
    var fileType: String {
        let ext = (primaryFile ?? url).pathExtension.uppercased()
        return primaryFile == nil && url.hasDirectoryPath ? (fileCount == 1 ? "1 file" : "Folder") : (ext.isEmpty ? "File" : ext)
    }
}

struct StorageReport {
    var items: [StorageItem] = []
    var availableBytes: Int64? = nil
    var totalBytes: Int64 { items.reduce(0) { $0 + $1.bytes } }
    func bytes(_ k: StorageItem.Kind) -> Int64 { items.filter { $0.kind == k }.reduce(0) { $0 + $1.bytes } }
    func items(_ k: StorageItem.Kind) -> [StorageItem] { items.filter { $0.kind == k }.sorted { $0.bytes > $1.bytes } }
}

enum StudioStorage {
    struct Roots {
        var projects: URL
        var inbox: URL
        var exports: URL
        var temporary: URL
        /// Older builds saved analyzer exports to Documents/Optimized Mods; they are listed and deletable too.
        var legacyExports: URL? = nil
        static var app: Roots {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("YTDStudio", isDirectory: true)
            return Roots(projects: support.appendingPathComponent("Projects", isDirectory: true),
                         inbox: support.appendingPathComponent("Inbox", isDirectory: true),
                         exports: support.appendingPathComponent("Exports", isDirectory: true),
                         temporary: FileManager.default.temporaryDirectory,
                         legacyExports: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("Optimized Mods", isDirectory: true))
        }
    }

    /// A new folder for one finished export (kept until saved or deleted by the user).
    static func makeExportDirectory(_ roots: Roots = .app) throws -> URL {
        let dir = roots.exports.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Bytes and file count of a file or folder (allocated size where available), and its newest modification.
    static func measure(_ url: URL) -> (bytes: Int64, files: Int, newest: Date) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .totalFileAllocatedSizeKey, .contentModificationDateKey]
        func size(_ v: URLResourceValues?) -> Int64 { Int64(v?.totalFileAllocatedSize ?? v?.fileSize ?? 0) }
        let own = try? url.resourceValues(forKeys: Set(keys))
        var newest = own?.contentModificationDate ?? .distantPast
        if own?.isRegularFile == true { return (size(own), 1, newest) }
        var total: Int64 = 0, count = 0
        if let walker = fm.enumerator(at: url, includingPropertiesForKeys: keys, options: []) {
            for case let f as URL in walker {
                let v = try? f.resourceValues(forKeys: Set(keys))
                if let d = v?.contentModificationDate, d > newest { newest = d }
                if v?.isRegularFile == true { total += size(v); count += 1 }
            }
        }
        return (total, count, newest)
    }

    private static func children(_ dir: URL) -> [URL] {
        (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [])) ?? []
    }

    /// Measures from file-system metadata only: no file content is read.
    private static func item(_ kind: StorageItem.Kind, _ name: String, _ url: URL, project: UUID? = nil) -> StorageItem? {
        let m = measure(url)
        guard m.files > 0 || kind == .temporary else { return nil }
        var i = StorageItem(kind: kind, name: name, url: url, bytes: m.bytes, fileCount: m.files, modified: m.newest, projectID: project)
        i.inUse = ActiveWorkRegistry.shared.contains(url)
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            let kids = children(url)
            if kids.count == 1, (try? kids[0].resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true { i.primaryFile = kids[0] }
        } else { i.primaryFile = url }
        return i
    }

    /// Size + SHA-256 of the first and last 64 KB: equal values mark POSSIBLE duplicates (128 KB read per file,
    /// never the whole file). `confirmDuplicate` compares whole files when the user asks.
    static func quickFingerprint(_ url: URL) -> String? {
        let size = StudioFiles.size(url)
        guard size >= 0, let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        var d = (try? h.read(upToCount: 65536)) ?? Data()
        if size > 131072 { try? h.seek(toOffset: UInt64(size - 65536)); d += (try? h.read(upToCount: 65536)) ?? Data() }
        return "\(size)-" + StudioHash.sha256Hex(d)
    }
    static func confirmDuplicate(_ a: URL, _ b: URL) -> Bool {
        StudioFiles.size(a) == StudioFiles.size(b) && (try? StudioHash.sha256Hex(of: a)) == (try? StudioHash.sha256Hex(of: b))
    }

    /// Groups of items whose single files have the same quick fingerprint (folders are not compared).
    static func possibleDuplicates(_ items: [StorageItem]) -> [[StorageItem]] {
        let files = items.filter { $0.kind != .temporary && $0.primaryFile != nil }
        let bySize = Dictionary(grouping: files) { $0.bytes }.values.filter { $0.count > 1 }
        var groups: [[StorageItem]] = []
        for g in bySize {
            let byPrint = Dictionary(grouping: g) { quickFingerprint($0.primaryFile!) ?? UUID().uuidString }
            groups += byPrint.values.filter { $0.count > 1 }
        }
        return groups.sorted { $0[0].bytes > $1[0].bytes }
    }

    /// An existing staged copy of the same file (same name and quick fingerprint) to reuse instead of copying
    /// again, so importing or re-optimising the same mod doesn't create duplicate staged entries.
    static func existingStagedCopy(name: String, fingerprint: String, roots: Roots = .app) -> URL? {
        for d in children(roots.inbox) {
            let f = d.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: f.path), quickFingerprint(f) == fingerprint {
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: d.path)   // kept by the 24 h purge
                return f
            }
        }
        return nil
    }

    /// True for a file that already is a staged copy (Inbox/<id>/name): it needs no second staging copy.
    /// Exports, kept mods and Documents are NOT treated this way, so a screen's cleanup can never delete them.
    static func isStagedCopy(_ url: URL, roots: Roots = .app) -> Bool {
        url.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent().deletingLastPathComponent().path
            == roots.inbox.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Everything the app is storing, by kind.
    static func scan(_ roots: Roots = .app) -> StorageReport {
        var r = StorageReport()
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        for p in children(roots.projects) {
            let id = UUID(uuidString: p.lastPathComponent)
            var label = p.lastPathComponent
            if let data = try? Data(contentsOf: p.appendingPathComponent("project.json")),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let n = obj["name"] as? String { label = n }
            if let i = item(.importedMod, label, p.appendingPathComponent("original", isDirectory: true), project: id) { r.items.append(i) }
            if let i = item(.export, label + " (optimised)", p.appendingPathComponent("optimized", isDirectory: true), project: id) { r.items.append(i) }
        }
        for d in children(roots.exports) {
            let files = children(d)
            if let i = item(.export, files.first?.lastPathComponent ?? d.lastPathComponent, d) { r.items.append(i) }
        }
        if let legacy = roots.legacyExports {
            for f in children(legacy) { if let i = item(.export, f.lastPathComponent, f) { r.items.append(i) } }
        }
        for d in children(roots.inbox) {
            let files = children(d)
            if let i = item(.staged, files.first?.lastPathComponent ?? d.lastPathComponent, d) { r.items.append(i) }
        }
        for t in children(roots.temporary) {
            if let i = item(.temporary, t.lastPathComponent, t), i.bytes > 0 || i.fileCount > 0 { r.items.append(i) }
        }
        r.availableBytes = availableBytes(at: roots.projects.deletingLastPathComponent())
        return r
    }

    /// Free space on the volume holding `url` (the "important usage" figure on iOS, like Settings ▸ Storage).
    static func availableBytes(at url: URL) -> Int64? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path) && probe.pathComponents.count > 1 { probe.deleteLastPathComponent() }
        #if os(iOS) || os(macOS)
        if let v = try? probe.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]), let b = v.volumeAvailableCapacityForImportantUsage { return b }
        #endif
        if let a = try? FileManager.default.attributesOfFileSystem(forPath: probe.path), let free = a[.systemFreeSize] as? NSNumber { return free.int64Value }
        return nil
    }

    // MARK: Deleting (only ever inside the given roots)

    private static func isInside(_ url: URL, _ roots: Roots) -> Bool {
        let p = url.standardizedFileURL.resolvingSymlinksInPath().path
        return ([roots.projects, roots.inbox, roots.exports, roots.temporary] + [roots.legacyExports].compactMap { $0 }).contains { root in
            let r = root.standardizedFileURL.resolvingSymlinksInPath().path
            return p.hasPrefix(r + "/") && p != r
        }
    }

    /// Deletes one item. Refuses anything outside the app's storage roots or in use by a running job.
    @discardableResult
    static func delete(_ item: StorageItem, roots: Roots = .app) throws -> Int64 {
        guard isInside(item.url, roots) else { throw YTDError("Refused: \(item.url.lastPathComponent) is not inside YTD Studio's storage.") }
        guard !ActiveWorkRegistry.shared.contains(item.url) else { throw YTDError("\(item.name) is in use by a running job.") }
        try FileManager.default.removeItem(at: item.url)
        // An emptied project folder keeps only its small history record.
        return item.bytes
    }

    /// Deletes temporary scratch data. `minimumAge`: entries changed more recently than this are kept, so a job
    /// that is still writing is never disturbed.
    static func deleteTemporary(_ roots: Roots = .app, minimumAge: TimeInterval) -> (count: Int, bytes: Int64) {
        var count = 0, bytes: Int64 = 0
        let cutoff = Date().addingTimeInterval(-minimumAge)
        for t in children(roots.temporary) where !ActiveWorkRegistry.shared.contains(t) {
            let m = measure(t)
            guard minimumAge <= 0 || m.newest < cutoff else { continue }
            if (try? FileManager.default.removeItem(at: t)) != nil { count += 1; bytes += m.bytes }
        }
        return (count, bytes)
    }

    /// Launch cleanup: scratch data from an interrupted or crashed run, and staged copies older than a day.
    /// Exports and imported mods are never touched here.
    /// Scratch entries untouched for `minimumAge` (2 minutes by default, so a document iOS is handing to the
    /// app at launch is never caught) are removed.
    static func cleanAbandoned(_ roots: Roots = .app, minimumAge: TimeInterval = 120) -> (count: Int, bytes: Int64) {
        var r = deleteTemporary(roots, minimumAge: minimumAge)
        let dayAgo = Date().addingTimeInterval(-24 * 3600)
        for d in children(roots.inbox) {
            let m = measure(d)
            if m.newest < dayAgo, !ActiveWorkRegistry.shared.contains(d), (try? FileManager.default.removeItem(at: d)) != nil { r.count += 1; r.bytes += m.bytes }
        }
        return r
    }

    /// Applies the policy when a screen holding an imported mod closes. `keepAnswer` is the user's answer when
    /// the policy is `.askEachTime` (nil = not asked: nothing is deleted). Returns what was removed.
    @discardableResult
    static func release(importedCopy: URL, policy: StoragePolicy, keepAnswer: Bool? = nil, roots: Roots = .app) -> Int64 {
        let keep: Bool
        switch policy {
        case .keepImports: keep = true
        case .askEachTime: keep = keepAnswer ?? true
        case .temporaryOnly, .keepExportsOnly: keep = false
        }
        ActiveWorkRegistry.shared.remove(importedCopy)
        // Another open screen still using the same staged copy keeps it.
        guard !keep, isInside(importedCopy, roots), FileManager.default.fileExists(atPath: importedCopy.path),
              !ActiveWorkRegistry.shared.contains(importedCopy) else { return 0 }
        let m = measure(importedCopy)
        // A staged single file lives in its own Inbox/<id>/ folder: remove that folder.
        let target = importedCopy.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == roots.inbox.standardizedFileURL.path
            ? importedCopy.deletingLastPathComponent() : importedCopy
        return (try? FileManager.default.removeItem(at: target)) != nil ? m.bytes : 0
    }

    /// Called after an export was saved to Files AND verified: removes the app's copy when the policy says so.
    @discardableResult
    static func exportSaved(_ export: URL, policy: StoragePolicy, roots: Roots = .app) -> Bool {
        guard policy.deletesExportAfterSave, isInside(export, roots), FileManager.default.fileExists(atPath: export.path),
              !ActiveWorkRegistry.shared.contains(export) else { return false }
        let parent = export.deletingLastPathComponent()
        let target = parent.deletingLastPathComponent().standardizedFileURL.path == roots.exports.standardizedFileURL.path ? parent : export
        return (try? FileManager.default.removeItem(at: target)) != nil
    }
}


// MARK: - Export finalisation

/// Gets a finished export to the user without extra copies in memory or on disk, and reports success only after
/// the written destination was checked.
enum ExportPipeline {
    /// The file handed to the system Save/Share sheet must carry `filename`. Same name: the export itself.
    /// Otherwise a hard link in a fresh folder (no data copied); a copy (APFS clone where available) only if
    /// linking is impossible. Never reads the file into memory. Returns the URL and whether it is a stand-in to
    /// remove afterwards.
    static func stageForPicker(_ src: URL, filename: String) throws -> (url: URL, temporary: Bool) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: src.path) else { throw YTDError("The file to export no longer exists. Prepare the export again.") }
        let size = StudioFiles.size(src)
        guard size > 0 else { throw YTDError("The file to export is empty, so nothing was saved.") }
        let name = filename.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_").trimmingCharacters(in: .whitespacesAndNewlines)
        if src.lastPathComponent == name || name.isEmpty { return (src, false) }
        let dir = fm.temporaryDirectory.appendingPathComponent("YTDStudio-Export-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        do { try fm.linkItem(at: src, to: url) } catch { try fm.copyItem(at: src, to: url) }
        guard StudioFiles.size(url) == size else { try? fm.removeItem(at: dir); throw YTDError("The export copy was incomplete. Try again.") }
        return (url, true)
    }

    /// Removes a stand-in made by `stageForPicker` (after success, cancel or failure). The export itself stays.
    static func discardStandIn(_ url: URL) {
        let dir = url.deletingLastPathComponent()
        if dir.lastPathComponent.hasPrefix("YTDStudio-Export-") { try? FileManager.default.removeItem(at: dir) }
    }

    enum Verification: Equatable { case verified(Int64), sizeMismatch(expected: Int64, found: Int64), unreadable }

    /// Checks the saved destination: it must exist and have exactly the export's size. (With `fullHash` the
    /// contents are compared too, streamed in 1 MB chunks.)
    static func verify(saved: URL, expected: URL, fullHash: Bool = false) -> Verification {
        let scoped = saved.startAccessingSecurityScopedResource()
        defer { if scoped { saved.stopAccessingSecurityScopedResource() } }
        var size: Int64 = -1
        #if canImport(Darwin)
        var coordErr: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: saved, options: [], error: &coordErr) { u in size = StudioFiles.size(u) }
        #endif
        if size < 0 { size = StudioFiles.size(saved) }
        let want = StudioFiles.size(expected)
        guard size >= 0 else { return .unreadable }
        guard size == want else { return .sizeMismatch(expected: want, found: size) }
        if fullHash, (try? StudioHash.sha256Hex(of: saved)) != (try? StudioHash.sha256Hex(of: expected)) { return .sizeMismatch(expected: want, found: size) }
        return .verified(size)
    }

    /// Several stored items as one ZIP, streamed (members over 64 MB are stored without being read into memory),
    /// then reopened to check every member is listed. Written into `directory` (an export folder).
    static func zipItems(_ urls: [URL], into directory: URL, name: String, cancel: CancelFlag = CancelFlag(), progress: (Int, Int) -> Void = { _, _ in }) throws -> URL {
        let fm = FileManager.default
        var members: [(String, URL)] = []
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue {
                for case let f as URL in fm.enumerator(at: u, includingPropertiesForKeys: [.isRegularFileKey]) ?? FileManager.DirectoryEnumerator() where (try? f.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
                    let rel = f.standardizedFileURL.path.replacingOccurrences(of: u.standardizedFileURL.path + "/", with: "")
                    members.append((u.lastPathComponent + "/" + rel, f))
                }
            } else { members.append((u.lastPathComponent, u)) }
        }
        guard !members.isEmpty else { throw YTDError("Nothing to export: the selected items hold no files.") }
        var seen = Set<String>()
        members = members.map { m in var p = m.0, i = 2; while seen.contains(p) { p = "\(i)_" + m.0; i += 1 }; seen.insert(p); return (p, m.1) }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let out = StudioFiles.uniqueURL(in: directory, name: name)
        let w = try ZipArchiveWriter(creating: out)
        for (i, m) in members.enumerated() {
            if cancel.isSet { try? fm.removeItem(at: out); throw ZipError.cancelled }
            let est = OperationEstimate.zipMember(bytes: StudioFiles.size(m.1))
            _ = try MemoryGovernor.shared.waitUntilAdmitted(est, cancel: cancel)
            try studioAutoreleasepool { try w.add(path: m.0, file: m.1, compress: StudioFiles.size(m.1) <= 64 << 20) }
            progress(i + 1, members.count)
        }
        _ = try w.finish()
        let listed = try ZipArchiveReader(url: out).entries.filter { !$0.isDirectory }.count
        guard listed == members.count else { try? fm.removeItem(at: out); throw YTDError("ZIP verification failed: \(listed) of \(members.count) files listed.") }
        return out
    }
}
