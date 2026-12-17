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

    private static func item(_ kind: StorageItem.Kind, _ name: String, _ url: URL, project: UUID? = nil) -> StorageItem? {
        let m = measure(url)
        guard m.files > 0 || kind == .temporary else { return nil }
        return StorageItem(kind: kind, name: name, url: url, bytes: m.bytes, fileCount: m.files, modified: m.newest, projectID: project)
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
        for t in children(roots.temporary) where !ActiveWorkRegistry.shared.contains(t) {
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
        guard !keep, isInside(importedCopy, roots), FileManager.default.fileExists(atPath: importedCopy.path) else { return 0 }
        let m = measure(importedCopy)
        // A staged single file lives in its own Inbox/<id>/ folder: remove that folder.
        let target = importedCopy.deletingLastPathComponent().deletingLastPathComponent().standardizedFileURL.path == roots.inbox.standardizedFileURL.path
            ? importedCopy.deletingLastPathComponent() : importedCopy
        return (try? FileManager.default.removeItem(at: target)) != nil ? m.bytes : 0
    }

    /// Called after an export was saved to Files: removes the app's copy when the policy says so.
    @discardableResult
    static func exportSaved(_ export: URL, policy: StoragePolicy, roots: Roots = .app) -> Bool {
        guard policy.deletesExportAfterSave, isInside(export, roots), FileManager.default.fileExists(atPath: export.path) else { return false }
        let parent = export.deletingLastPathComponent()
        let target = parent.deletingLastPathComponent().standardizedFileURL.path == roots.exports.standardizedFileURL.path ? parent : export
        return (try? FileManager.default.removeItem(at: target)) != nil
    }
}
