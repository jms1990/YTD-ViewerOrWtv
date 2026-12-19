import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

// Static analysis of ASI/DLL plugins (Microsoft PE/COFF specification) and script/config mods.
// Nothing here executes or rewrites a binary. Results describe what the file declares; they are not
// proof that a plugin works in a particular GTA V build or port.

struct PEImage {
    enum Machine: UInt16 {
        case i386 = 0x014C, amd64 = 0x8664, arm = 0x01C0, armNT = 0x01C4, arm64 = 0xAA64
        var title: String {
            switch self {
            case .i386: return "x86 (32-bit)"
            case .amd64: return "x64 (64-bit)"
            case .arm, .armNT: return "ARM (32-bit)"
            case .arm64: return "ARM64"
            }
        }
    }
    struct Section { let name: String, virtualAddress: UInt32, virtualSize: UInt32, rawOffset: UInt32, rawSize: UInt32, characteristics: UInt32 }

    let machineRaw: UInt16
    var machine: Machine? { Machine(rawValue: machineRaw) }
    let is64BitOptionalHeader: Bool
    let characteristics: UInt16
    let timeDateStamp: UInt32
    let subsystem: UInt16
    let sections: [Section]
    let imports: [String: [String]]      // DLL -> imported symbol names (ordinals as "#n")
    let exports: [String]
    let isDotNet: Bool
    let dotNetRuntime: String?
    let dotNetReferences: [String]
    /// CLR header flags: ILONLY (0x1) without 32BITREQUIRED (0x2) = AnyCPU, loadable by a 64-bit process.
    let clrFlags: UInt32
    var isAnyCPU: Bool { isDotNet && clrFlags & 0x1 != 0 && clrFlags & 0x2 == 0 }
    let imageSize: Int

    var isDLL: Bool { characteristics & 0x2000 != 0 }
    var importedDLLs: [String] { imports.keys.sorted() }

    init(data d: Data) throws {
        func u16(_ o: Int) throws -> UInt16 { try d.u16(o) }
        func u32(_ o: Int) throws -> UInt32 { try d.u32(o) }
        guard d.count >= 0x40, d[0] == 0x4D, d[1] == 0x5A else { throw YTDError("Not a PE file (missing MZ header).") }
        let pe = Int(try u32(0x3C))
        guard pe > 0, pe + 24 <= d.count, try u32(pe) == 0x0000_4550 else { throw YTDError("Not a PE file (missing PE\\0\\0 signature).") }
        machineRaw = try u16(pe + 4)
        let nSections = Int(try u16(pe + 6))
        timeDateStamp = try u32(pe + 8)
        let optSize = Int(try u16(pe + 20))
        characteristics = try u16(pe + 22)
        let opt = pe + 24
        guard optSize >= 0x60, opt + optSize <= d.count, nSections <= 96 else { throw YTDError("PE optional header is truncated or invalid.") }
        let magic = try u16(opt)
        guard magic == 0x10B || magic == 0x20B else { throw YTDError(String(format: "Unknown optional header magic 0x%04X.", magic)) }
        is64BitOptionalHeader = magic == 0x20B
        subsystem = try u16(opt + 68)
        let dirBase = opt + (is64BitOptionalHeader ? 112 : 96)
        let dirCount = Int(try u32(opt + (is64BitOptionalHeader ? 108 : 92)))
        func directory(_ i: Int) -> (rva: UInt32, size: UInt32)? {
            guard i < dirCount, dirBase + i * 8 + 8 <= opt + optSize,
                  let r = try? u32(dirBase + i * 8), let s = try? u32(dirBase + i * 8 + 4), r != 0 else { return nil }
            return (r, s)
        }
        var secs: [Section] = []
        let st = opt + optSize
        for i in 0..<nSections {
            let b = st + i * 40
            guard b + 40 <= d.count else { throw YTDError("Section table is truncated.") }
            let nameBytes = d.subdata(in: b..<(b + 8)).prefix { $0 != 0 }
            secs.append(Section(name: String(decoding: nameBytes, as: UTF8.self), virtualAddress: try u32(b + 12), virtualSize: try u32(b + 8),
                                rawOffset: try u32(b + 20), rawSize: try u32(b + 16), characteristics: try u32(b + 36)))
        }
        sections = secs
        func fileOffset(_ rva: UInt32) -> Int? {
            for s in secs where rva >= s.virtualAddress && rva < s.virtualAddress + max(s.virtualSize, s.rawSize) {
                let o = Int(rva - s.virtualAddress) + Int(s.rawOffset)
                return o < d.count ? o : nil
            }
            return nil
        }
        func cString(_ rva: UInt32, max: Int = 512) -> String? {
            guard let o = fileOffset(rva) else { return nil }
            var e = o
            while e < d.count, e - o < max, d[e] != 0 { e += 1 }
            return String(bytes: d.subdata(in: o..<e), encoding: .ascii)
        }

        var imps: [String: [String]] = [:]
        if let dir = directory(1), var o = fileOffset(dir.rva) {
            var guardCount = 0
            while o + 20 <= d.count, guardCount < 1024 {
                let ilt = try u32(o), nameRVA = try u32(o + 12), iat = try u32(o + 16)
                if ilt == 0 && nameRVA == 0 && iat == 0 { break }
                guard let dll = cString(nameRVA), !dll.isEmpty else { break }
                var names: [String] = []
                if var t = fileOffset(ilt != 0 ? ilt : iat) {
                    let step = is64BitOptionalHeader ? 8 : 4
                    while t + step <= d.count, names.count < 4096 {
                        let v: UInt64 = is64BitOptionalHeader ? try d.u64(t) : UInt64(try u32(t))
                        if v == 0 { break }
                        let ordinal = is64BitOptionalHeader ? (v >> 63) != 0 : (v >> 31) != 0
                        if ordinal { names.append("#\(v & 0xFFFF)") }
                        else if let n = cString(UInt32(v & 0x7FFF_FFFF) + 2) { names.append(n) }
                        t += step
                    }
                }
                imps[dll.lowercased(), default: []] += names
                o += 20; guardCount += 1
            }
        }
        imports = imps

        var exps: [String] = []
        if let dir = directory(0), let o = fileOffset(dir.rva), o + 40 <= d.count {
            let count = min(Int(try u32(o + 24)), 8192)
            if let names = fileOffset(try u32(o + 32)) {
                for i in 0..<count where names + i * 4 + 4 <= d.count {
                    if let n = cString(try u32(names + i * 4)) { exps.append(n) }
                }
            }
        }
        exports = exps

        // CLR header (data directory 14) marks a .NET assembly; metadata root carries the runtime string.
        var runtime: String? = nil, refs: [String] = []
        let clr = directory(14)
        isDotNet = clr != nil
        clrFlags = clr.flatMap { fileOffset($0.rva) }.flatMap { try? u32($0 + 16) } ?? 0
        if let clr, let o = fileOffset(clr.rva), o + 16 <= d.count, let meta = fileOffset(try u32(o + 8)),
           meta + 16 <= d.count, try u32(meta) == 0x424A_5342 {
            let len = Int(try u32(meta + 12))
            if meta + 16 + len <= d.count {
                runtime = String(bytes: d.subdata(in: (meta + 16)..<(meta + 16 + len)).prefix { $0 != 0 }, encoding: .ascii)
            }
            // Assembly references are found by name in the #Strings heap; a name scan is enough to
            // report dependencies without implementing the full ECMA-335 table decoder.
            let wanted = ["ScriptHookVDotNet", "ScriptHookVDotNet2", "ScriptHookVDotNet3", "NativeUI", "LemonUI.SHVDN2", "LemonUI.SHVDN3",
                          "iFruitAddon2", "Newtonsoft.Json", "System.Windows.Forms", "RAGENativeUI", "RagePluginHook"]
            let text = String(decoding: d, as: UTF8.self)
            refs = wanted.filter { text.contains($0 + "\0") || text.contains($0 + ".dll") }
        }
        dotNetRuntime = runtime; dotNetReferences = refs
        imageSize = d.count
    }
}

struct PluginReport {
    var fileName: String
    var kind: String
    var architecture: String = "n/a"
    var findings: [String] = []
    var warnings: [String] = []
    var dependencies: [String] = []
    var compatible64Bit: Bool? = nil
}

enum PluginScriptAnalyzer {
    /// GTA V (PC) is a 64-bit process: an ASI/DLL must be x64 to load into it.
    static let knownLoaders: [String: String] = [
        "scripthookv.dll": "Script Hook V (native .asi loader host)",
        "scripthookvdotnet.dll": "Script Hook V .NET",
        "scripthookvdotnet2.dll": "Script Hook V .NET (v2 API)",
        "scripthookvdotnet3.dll": "Script Hook V .NET (v3 API)",
        "dinput8.dll": "ASI loader (dinput8 proxy)",
        "version.dll": "ASI loader (version proxy)",
        "ragepluginhook.exe": "RAGE Plugin Hook",
    ]
    static let systemDLLs: Set<String> = ["kernel32.dll", "user32.dll", "advapi32.dll", "gdi32.dll", "shell32.dll", "ole32.dll", "oleaut32.dll",
        "ws2_32.dll", "winmm.dll", "msvcrt.dll", "ntdll.dll", "comdlg32.dll", "shlwapi.dll", "psapi.dll", "dbghelp.dll", "version.dll",
        "d3d11.dll", "dxgi.dll", "d3dcompiler_47.dll", "xinput1_3.dll", "xinput1_4.dll", "bcrypt.dll", "crypt32.dll", "wininet.dll",
        "winhttp.dll", "iphlpapi.dll", "setupapi.dll", "imm32.dll", "comctl32.dll", "uxtheme.dll", "dwmapi.dll", "mscoree.dll", "dinput8.dll"]

    static func isRuntimeDLL(_ n: String) -> Bool {
        n.hasPrefix("api-ms-win-") || n.hasPrefix("ext-ms-") || n.hasPrefix("vcruntime") || n.hasPrefix("msvcp") || n.hasPrefix("ucrtbase")
            || n.hasPrefix("concrt") || n.hasPrefix("python")
    }

    static func analyzeBinary(name: String, data: Data, availableFiles: Set<String> = []) -> PluginReport {
        var r = PluginReport(fileName: name, kind: name.lowercased().hasSuffix(".asi") ? "ASI plugin" : "DLL")
        let pe: PEImage
        do { pe = try PEImage(data: data) } catch { r.warnings.append(error.localizedDescription); return r }
        r.architecture = pe.machine?.title ?? String(format: "unknown machine 0x%04X", pe.machineRaw)
        r.compatible64Bit = (pe.machine == .amd64 && pe.is64BitOptionalHeader) || pe.isAnyCPU
        if pe.isAnyCPU { r.architecture = "AnyCPU (.NET IL only)" }
        r.findings.append(pe.isDLL ? "PE DLL image" : "PE executable image (not flagged as DLL)")
        r.findings.append("\(pe.sections.count) sections: " + pe.sections.map(\.name).joined(separator: ", "))
        if pe.isDotNet {
            r.kind += " (.NET assembly)"
            r.findings.append(".NET runtime: \(pe.dotNetRuntime ?? "unknown")")
            for ref in pe.dotNetReferences { r.dependencies.append(ref + ".dll") }
            if !pe.dotNetReferences.contains(where: { $0.hasPrefix("ScriptHookVDotNet") }) && name.lowercased().hasSuffix(".dll") {
                r.findings.append("No Script Hook V .NET reference found; may be a helper library rather than a script.")
            }
        }
        if r.compatible64Bit == false {
            r.warnings.append("Built for \(r.architecture). GTA V for PC is 64-bit, so this binary cannot be loaded into the game process.")
        }
        if r.kind.hasPrefix("ASI"), !pe.isDLL { r.warnings.append("ASI files must be DLL images; this one is not flagged as a DLL.") }
        for dll in pe.importedDLLs {
            if let what = knownLoaders[dll] { r.findings.append("Requires \(what) [\(dll)]") }
            if systemDLLs.contains(dll) || isRuntimeDLL(dll) { continue }
            r.dependencies.append(dll)
        }
        if !pe.exports.isEmpty { r.findings.append("Exports: " + pe.exports.prefix(12).joined(separator: ", ") + (pe.exports.count > 12 ? " …" : "")) }
        if pe.imports["scripthookv.dll"] != nil, !availableFiles.contains("scripthookv.dll") {
            r.warnings.append("ScriptHookV.dll is imported but not included in this mod; it must already be installed in the game folder.")
        }
        for dep in r.dependencies where !availableFiles.contains(dep.lowercased()) && knownLoaders[dep.lowercased()] == nil {
            r.warnings.append("Dependency \(dep) is not part of this mod package; it must already be installed in the game folder.")
        }
        r.dependencies = Array(Set(r.dependencies)).sorted()
        return r
    }

    /// Script/config analysis. Source scripts are read as text only, never executed.
    static func analyzeText(name: String, data: Data) -> PluginReport {
        let ext = (name as NSString).pathExtension.lowercased()
        var r = PluginReport(fileName: name, kind: ext.uppercased() + " file")
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            r.warnings.append("Not readable as text."); return r
        }
        let lines = text.components(separatedBy: .newlines)
        func matches(_ pattern: String) -> [String] {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines]) else { return [] }
            let ns = text as NSString
            return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
                $0.numberOfRanges > 1 ? ns.substring(with: $0.range(at: 1)) : nil
            }
        }
        switch ext {
        case "cs":
            r.kind = "C# script source"
            let usings = Set(matches(#"^\s*using\s+([A-Za-z0-9_.]+)\s*;"#))
            r.dependencies = usings.sorted()
            if usings.contains("GTA") || usings.contains(where: { $0.hasPrefix("GTA.") }) { r.findings.append("Script Hook V .NET script (uses namespace GTA)") }
            if usings.contains(where: { $0.hasPrefix("LemonUI") }) { r.findings.append("Requires LemonUI") }
            if usings.contains("NativeUI") { r.findings.append("Requires NativeUI") }
            if usings.contains("Rage") || usings.contains("LSPD_First_Response") { r.findings.append("RAGE Plugin Hook / LSPDFR plugin source") }
            let classes = matches(#"class\s+([A-Za-z0-9_]+)\s*:\s*Script\b"#)
            if !classes.isEmpty { r.findings.append("Script classes: " + classes.joined(separator: ", ")) }
            r.warnings += balanceWarnings(text, pairs: [("{", "}"), ("(", ")")])
        case "lua":
            r.kind = "Lua script source"
            r.dependencies = Array(Set(matches(#"require\s*\(?\s*["']([^"']+)["']"#))).sorted()
        case "js":
            r.kind = "JavaScript source"
            r.dependencies = Array(Set(matches(#"require\(\s*["']([^"']+)["']\s*\)"#) + matches(#"^\s*import\s+[^;]*?from\s+["']([^"']+)["']"#))).sorted()
            r.warnings += balanceWarnings(text, pairs: [("{", "}"), ("(", ")")])
        case "ini", "cfg":
            r.kind = "INI configuration"
            var section = "", seen: [String: Int] = [:], bad = 0, sections = 0
            for (i, raw) in lines.enumerated() {
                let l = raw.trimmingCharacters(in: .whitespaces)
                if l.isEmpty || l.hasPrefix(";") || l.hasPrefix("#") || l.hasPrefix("//") { continue }
                if l.hasPrefix("[") {
                    guard l.hasSuffix("]") else { r.warnings.append("Line \(i + 1): unterminated section header"); bad += 1; continue }
                    section = String(l.dropFirst().dropLast()); sections += 1; continue
                }
                guard let eq = l.firstIndex(of: "=") else { r.warnings.append("Line \(i + 1): not a key=value line"); bad += 1; continue }
                let key = section + "." + l[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
                if let first = seen[key] { r.warnings.append("Line \(i + 1): duplicate key \(key) (first on line \(first))") } else { seen[key] = i + 1 }
            }
            r.findings.append("\(sections) section(s), \(seen.count) key(s)" + (bad == 0 ? ", syntax OK" : ""))
        case "json":
            r.kind = "JSON"
            do {
                let obj = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
                if let dict = obj as? [String: Any] { r.findings.append("Valid JSON object with keys: " + dict.keys.sorted().prefix(20).joined(separator: ", ")) }
                else { r.findings.append("Valid JSON") }
            } catch { r.warnings.append("Invalid JSON: \(error.localizedDescription)") }
        case "xml", "meta":
            r.kind = "XML"
            let p = XMLParser(data: data)
            if p.parse() { r.findings.append("Well-formed XML") } else { r.warnings.append("XML is not well-formed: \(p.parserError?.localizedDescription ?? "parse error") at line \(p.lineNumber)") }
        default:
            r.findings.append("\(lines.count) line(s)")
        }
        r.findings.append("\(lines.count) line(s), \(data.count) bytes")
        return r
    }

    /// Bracket balance ignoring string/char literals and comments (a static sanity check, not a compiler).
    static func balanceWarnings(_ text: String, pairs: [(Character, Character)]) -> [String] {
        var counts: [Character: Int] = [:]
        var inString: Character? = nil, escape = false, lineComment = false, blockComment = false
        var prev: Character = " "
        for c in text {
            if lineComment { if c == "\n" { lineComment = false }; prev = c; continue }
            if blockComment { if prev == "*" && c == "/" { blockComment = false }; prev = c; continue }
            if let q = inString {
                if escape { escape = false } else if c == "\\" { escape = true } else if c == q || c == "\n" { inString = nil }
                prev = c; continue
            }
            if prev == "/" && c == "/" { lineComment = true; prev = c; continue }
            if prev == "/" && c == "*" { blockComment = true; prev = " "; continue }
            if c == "\"" || c == "'" { inString = c; prev = c; continue }
            counts[c, default: 0] += 1
            prev = c
        }
        return pairs.compactMap { (o, cl) in
            let a = counts[o] ?? 0, b = counts[cl] ?? 0
            return a == b ? nil : "Unbalanced \(o)\(cl): \(a) opening vs \(b) closing"
        }
    }
}
