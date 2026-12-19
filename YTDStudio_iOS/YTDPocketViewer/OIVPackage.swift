import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// OpenIV package (.oiv) engine. An .oiv is a ZIP holding assembly.xml (install instructions),
// content/ (source files) and an optional icon. The instructions are interpreted here as data;
// nothing in a package is ever executed. Supported install operations:
//   <add source="...">target</add>          loose file or archive member add/replace
//   <delete>target</delete>                 loose file or archive member delete
//   <archive path=".." type="RPF7">         nested archive scope (any depth)
//   <text path=".."><add append="First|Last">line</add></text>   line append to a text file
// Recognised but NOT applied (reported to the user): <xml> XPath edits, <text> insert/replace/delete,
// <defaultText>/<defaultXml>, and any unknown element.

struct OIVOperation: Identifiable, Hashable {
    enum Action: String { case add, delete, textAppend, unsupported }
    let id: Int
    let action: Action
    /// Chain of archive paths from the game root (empty = loose file in the game folder).
    let archiveChain: [String]
    let target: String
    let source: String?
    let detail: String
    var displayTarget: String { (archiveChain + [target]).joined(separator: " ▸ ") }
    var conflictKey: String { (archiveChain + [target]).joined(separator: "|").lowercased().replacingOccurrences(of: "\\", with: "/") }
}

struct OIVPackage {
    var name = "", version = "", author = "", description = "", packageVersion = "", target = ""
    var operations: [OIVOperation] = []
    var archivesCreatedIfMissing: Set<String> = []
    var entries: [ZipArchiveReader.Entry] = []

    var conflicts: [String: [OIVOperation]] {
        Dictionary(grouping: operations.filter { $0.action == .add || $0.action == .delete }, by: \.conflictKey).filter { $0.value.count > 1 }
    }
    var unsupported: [OIVOperation] { operations.filter { $0.action == .unsupported } }
    func missingSources() -> [OIVOperation] {
        let have = Set(entries.map { $0.path.lowercased() })
        return operations.filter { op in
            guard let s = op.source else { return false }
            return !have.contains(("content/" + s).replacingOccurrences(of: "\\", with: "/").lowercased())
        }
    }

    static func open(_ url: URL) throws -> (OIVPackage, ZipArchiveReader) {
        let zip = try ZipArchiveReader(url: url)
        guard let asm = zip.entry("assembly.xml") else { throw YTDError("assembly.xml not found: this is not an OpenIV package.") }
        var pkg = try parse(assembly: try zip.data(asm, maximumBytes: 16 << 20))
        pkg.entries = zip.entries
        return (pkg, zip)
    }

    static func parse(assembly: Data) throws -> OIVPackage {
        let delegate = AssemblyParser()
        let parser = XMLParser(data: assembly)
        parser.delegate = delegate
        guard parser.parse() else {
            throw YTDError("assembly.xml is not well-formed XML (line \(parser.lineNumber)): \(parser.parserError?.localizedDescription ?? "parse error")")
        }
        guard delegate.sawPackage else { throw YTDError("assembly.xml has no <package> root.") }
        guard delegate.stack.isEmpty else { throw YTDError("assembly.xml ends inside <\(delegate.stack.last ?? "")>: the file is truncated.") }
        return delegate.package
    }

    private final class AssemblyParser: NSObject, XMLParserDelegate {
        var package = OIVPackage()
        var sawPackage = false
        var stack: [String] = []
        var archives: [String] = []
        var textTarget: String? = nil
        var text = ""
        var attributes: [String: String] = [:]
        var nextID = 0
        var inContent = false

        func add(_ action: OIVOperation.Action, target: String, source: String? = nil, detail: String = "") {
            package.operations.append(OIVOperation(id: nextID, action: action, archiveChain: archives, target: target, source: source, detail: detail))
            nextID += 1
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            stack.append(name); text = ""; attributes = a
            switch name {
            case "package": sawPackage = true; package.packageVersion = a["version"] ?? ""; package.target = a["target"] ?? ""
            case "content": inContent = true
            case "archive" where inContent:
                let p = a["path"] ?? ""
                archives.append(p)
                if (a["createIfNotExist"] ?? "").lowercased() == "true" { package.archivesCreatedIfMissing.insert(archives.joined(separator: "|")) }
                if let t = a["type"], t.uppercased() != "RPF7" { add(.unsupported, target: p, detail: "archive type \(t) is not RPF7") }
            case "text" where inContent: textTarget = a["path"] ?? ""
            case "xml", "defaultText", "defaultXml":
                if inContent { add(.unsupported, target: a["path"] ?? "", detail: "<\(name)> edits are shown but not applied (XPath editing is not available on iOS)") }
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) { text += string }
        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) { text += String(decoding: CDATABlock, as: UTF8.self) }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let parent = stack.dropLast().last ?? ""
            switch (parent, name) {
            case ("metadata", "name"): package.name = value
            case ("metadata", "description"): package.description = value
            case ("version", "major"): package.version = value + package.version
            case ("version", "minor"): package.version += "." + value
            case ("version", "tag"): package.version += " " + value
            case ("author", "displayName"): package.author = value
            default: break
            }
            if inContent && stack.contains("xml") == false {
                if let t = textTarget, parent == "text" {
                    if name == "add" {
                        let where_ = (attributes["append"] ?? "Last")
                        add(.textAppend, target: t, detail: where_ + "\n" + value)
                    } else if ["insert", "replace", "delete"].contains(name) {
                        add(.unsupported, target: t, detail: "text <\(name)> is shown but not applied")
                    }
                } else if name == "add", ["content", "archive"].contains(parent) {
                    add(.add, target: value, source: attributes["source"])
                } else if name == "delete", ["content", "archive"].contains(parent) {
                    add(.delete, target: value)
                } else if ["content", "archive"].contains(parent), !["add", "delete", "archive", "text", "xml", "defaultText", "defaultXml"].contains(name) {
                    add(.unsupported, target: value, detail: "unknown instruction <\(name)>")
                }
            }
            if name == "archive", inContent { _ = archives.popLast() }
            if name == "text" { textTarget = nil }
            if name == "content" { inContent = false }
            stack.removeLast(); text = ""
        }
    }
}

/// Applies supported OIV operations to a staged copy of game files under `gameRoot` (e.g. a folder the
/// user exported from their game install). Every file that will change is backed up first; `rollback`
/// restores them. Archives are rebuilt to new files and swapped in only after validation.
enum OIVInstaller {
    struct Result {
        var applied: [OIVOperation] = []
        var skipped: [(OIVOperation, String)] = []
        var backups: [(original: URL, backup: URL)] = []
        var created: [URL] = []
    }

    static func apply(_ pkg: OIVPackage, zip: ZipArchiveReader, gameRoot: URL, cancel: CancelFlag? = nil) throws -> Result {
        // Preflight: refuse before touching anything if the package is incomplete.
        let missing = pkg.missingSources()
        guard missing.isEmpty else {
            throw YTDError("The package is missing \(missing.count) source file(s) (e.g. content/\(missing[0].source ?? "")). Nothing was installed.")
        }
        var result = Result()
        let fm = FileManager.default
        let work = try StudioFiles.makeWorkDirectory("OIVInstall")
        defer { StudioFiles.finishWorkDirectory(work) }
        let backupDir = gameRoot.appendingPathComponent(".ytdstudio-backup-\(Int(Date().timeIntervalSince1970))", isDirectory: true)

        func local(_ p: String) throws -> URL {
            let n = p.replacingOccurrences(of: "\\", with: "/")
            guard StudioFiles.isSafeRelativePath(n) else { throw YTDError("Unsafe target path \(p)") }
            return gameRoot.appendingPathComponent(n)
        }
        func backup(_ url: URL) throws {
            // Only files that existed before this install are backed up; files it created are removed on rollback.
            guard fm.fileExists(atPath: url.path), !result.created.contains(url),
                  !result.backups.contains(where: { $0.original == url }) else { return }
            let rel = url.path.replacingOccurrences(of: gameRoot.path + "/", with: "")
            let b = backupDir.appendingPathComponent(rel)
            try fm.createDirectory(at: b.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: url, to: b)
            result.backups.append((url, b))
        }
        func source(_ op: OIVOperation) throws -> URL {
            guard let s = op.source, let e = zip.entry("content/" + s.replacingOccurrences(of: "\\", with: "/")) else {
                throw YTDError("Source file \(op.source ?? "?") is missing from the package.")
            }
            let u = work.appendingPathComponent(UUID().uuidString)
            try zip.extract(e, to: u, cancel: cancel)
            return u
        }

        do {
            // Loose files first.
            for op in pkg.operations where op.archiveChain.isEmpty {
                if cancel?.isSet == true { throw ZipError.cancelled }
                switch op.action {
                case .add:
                    let dst = try local(op.target)
                    let src = try source(op)
                    try backup(dst)
                    if !fm.fileExists(atPath: dst.path) { result.created.append(dst) }
                    try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fm.removeItem(at: dst); try fm.copyItem(at: src, to: dst)
                    result.applied.append(op)
                case .delete:
                    let dst = try local(op.target)
                    guard fm.fileExists(atPath: dst.path) else { result.skipped.append((op, "file not present")); continue }
                    try backup(dst); try fm.removeItem(at: dst); result.applied.append(op)
                case .textAppend:
                    let dst = try local(op.target)
                    guard let nl = op.detail.firstIndex(of: "\n") else { continue }
                    let mode = op.detail[..<nl], line = String(op.detail[op.detail.index(after: nl)...])
                    try backup(dst)
                    var text = (try? String(contentsOf: dst, encoding: .utf8)) ?? ""
                    if text.components(separatedBy: .newlines).contains(line) { result.skipped.append((op, "line already present")); continue }
                    if mode.lowercased() == "first" { text = line + "\n" + text } else { if !text.isEmpty && !text.hasSuffix("\n") { text += "\n" }; text += line + "\n" }
                    try text.write(to: dst, atomically: true, encoding: .utf8)
                    result.applied.append(op)
                case .unsupported:
                    result.skipped.append((op, op.detail))
                }
            }
            // Archive operations, grouped by the outermost archive.
            let archived = pkg.operations.filter { !$0.archiveChain.isEmpty }
            for outer in Array(Set(archived.map { $0.archiveChain[0] })).sorted() {
                let ops = archived.filter { $0.archiveChain[0] == outer }
                let url = try local(outer)
                guard fm.fileExists(atPath: url.path) else {
                    for op in ops { result.skipped.append((op, "archive \(outer) not present in the staged game folder")) }
                    continue
                }
                let rebuilt = work.appendingPathComponent("rebuilt-\(UUID().uuidString).rpf")
                let (done, skipped) = try applyArchive(url, chain: [outer], ops: ops, out: rebuilt, depth: 0, work: work, source: source)
                result.skipped += skipped
                guard !done.isEmpty else { continue }
                let issues = RPF7ArchiveValidator.validate(rebuilt)
                guard issues.isEmpty else { throw YTDError("Rebuilt \(outer) failed validation: \(issues.prefix(3).joined(separator: "; "))") }
                try backup(url)
                try fm.removeItem(at: url)              // a verified backup exists at this point
                try fm.moveItem(at: rebuilt, to: url)
                result.applied += done
            }
        } catch {
            try? rollback(result)
            throw error
        }
        return result
    }

    private static func applyArchive(_ url: URL, chain: [String], ops: [OIVOperation], out: URL, depth: Int, work: URL,
                                     source: (OIVOperation) throws -> URL) throws -> ([OIVOperation], [(OIVOperation, String)]) {
        guard depth < 6 else { return ([], ops.map { ($0, "archive nesting too deep") }) }
        let editor = try RPF7ArchiveEditor(url: url, workDirectory: work.appendingPathComponent(UUID().uuidString))
        defer { editor.cleanup() }
        var done: [OIVOperation] = [], skipped: [(OIVOperation, String)] = []
        func norm(_ p: String) -> String { p.replacingOccurrences(of: "\\", with: "/") }
        for op in ops where op.archiveChain.count == chain.count {
            let path = norm(op.target)
            switch op.action {
            case .add:
                let src = try source(op)
                if editor.find(path) != nil { try editor.replace(path, with: src) } else { try editor.insert(path, from: src) }
                done.append(op)
            case .delete:
                if editor.find(path) != nil { try editor.delete(path, recursive: true); done.append(op) } else { skipped.append((op, "member not present")) }
            default: skipped.append((op, op.action == .unsupported ? op.detail : "text edits inside archives are not applied"))
            }
        }
        let deeper = ops.filter { $0.archiveChain.count > chain.count }
        for inner in Array(Set(deeper.map { $0.archiveChain[chain.count] })).sorted() {
            let innerOps = deeper.filter { $0.archiveChain[chain.count] == inner }
            guard let node = editor.find(norm(inner)) else { skipped += innerOps.map { ($0, "nested archive \(inner) not present") }; continue }
            let extracted = work.appendingPathComponent("inner-\(UUID().uuidString).rpf")
            try editor.extract(node, to: extracted)
            let rebuilt = work.appendingPathComponent("inner-rebuilt-\(UUID().uuidString).rpf")
            let (d, s) = try applyArchive(extracted, chain: chain + [inner], ops: innerOps, out: rebuilt, depth: depth + 1, work: work, source: source)
            skipped += s
            if !d.isEmpty { try editor.replace(norm(inner), with: rebuilt); done += d }
        }
        if !done.isEmpty { try editor.rebuild(to: out) }
        return (done, skipped)
    }

    /// Restores every backed-up file and removes files the install created.
    static func rollback(_ r: Result) throws {
        let fm = FileManager.default
        for c in r.created where !r.backups.contains(where: { $0.original == c }) { try? fm.removeItem(at: c) }
        for b in r.backups.reversed() {
            try? fm.removeItem(at: b.original)
            try fm.copyItem(at: b.backup, to: b.original)
        }
    }
}
