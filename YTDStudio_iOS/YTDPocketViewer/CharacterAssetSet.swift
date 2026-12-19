import Foundation
import SwiftUI

/// Finds companion files belonging to the same GTA character/resource basename.
/// It intentionally scans only the containing folder and conventional GTA subfolders;
/// it never performs an unbounded walk through the user's whole Files provider.
struct CharacterAssetCompanion: Identifiable {
    let url: URL
    let role: String
    var id: String { url.standardizedFileURL.path }
}

enum CharacterAssetSetDetector {
    static let resourceRoles: [String: String] = [
        "ydr": "Drawable / model", "ydd": "Drawable dictionary", "yft": "Fragment / physics model",
        "ytd": "Texture dictionary", "ybn": "Collision bounds", "ytyp": "Archetype definitions",
        "ymt": "Character metadata", "ycd": "Animation dictionary", "ypt": "Particle effects",
        "ymap": "Map placement", "ynv": "Navigation data", "meta": "Metadata", "xml": "XML metadata",
        "dds": "Texture image", "png": "Texture image", "ytd.xml": "Texture metadata"
    ]
    static let characterExtensions = Set(["ydr", "ydd", "yft", "ytd", "ybn", "ytyp", "ymt", "ycd", "ypt", "ymap", "ynv", "meta", "xml", "dds", "png"])

    static func detect(for url: URL) -> [CharacterAssetCompanion] {
        let base = url.deletingPathExtension().lastPathComponent.lowercased()
        guard !base.isEmpty else { return [] }
        let root = url.deletingLastPathComponent()
        let fm = FileManager.default
        var folders = [root]
        for name in ["stream", "data", "metadata", "textures", "models", "character", "characters"] {
            let candidate = root.appendingPathComponent(name, isDirectory: true)
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: candidate.path, isDirectory: &isDirectory), isDirectory.boolValue { folders.append(candidate) }
        }
        var found: [String: CharacterAssetCompanion] = [:]
        for folder in folders {
            guard let urls = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            for candidate in urls {
                guard candidate.deletingPathExtension().lastPathComponent.lowercased() == base else { continue }
                let ext = candidate.pathExtension.lowercased()
                guard characterExtensions.contains(ext), candidate.standardizedFileURL != url.standardizedFileURL else { continue }
                let values = try? candidate.resourceValues(forKeys: [.isRegularFileKey])
                guard values?.isRegularFile == true else { continue }
                found[candidate.standardizedFileURL.path] = CharacterAssetCompanion(url: candidate, role: resourceRoles[ext] ?? "Character resource")
            }
        }
        let currentRole = resourceRoles[url.pathExtension.lowercased()] ?? "Character resource"
        let current = CharacterAssetCompanion(url: url, role: currentRole)
        return ([current] + found.values).sorted { lhs, rhs in
            if lhs.url.standardizedFileURL == url.standardizedFileURL { return true }
            if rhs.url.standardizedFileURL == url.standardizedFileURL { return false }
            return lhs.url.lastPathComponent.localizedCaseInsensitiveCompare(rhs.url.lastPathComponent) == .orderedAscending
        }
    }

    static func isCharacterResource(_ ext: String) -> Bool { characterExtensions.contains(ext.lowercased()) && ["ydr", "ydd", "yft", "ytd", "ybn", "ytyp", "ymt", "ycd", "ypt", "ymap", "ynv"].contains(ext.lowercased()) }
}

struct CharacterAssetSetPanel: View {
    let files: [CharacterAssetCompanion]
    let currentURL: URL
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("AUTO-DETECTED CHARACTER SET", systemImage: "person.crop.square.filled.and.at.rectangle")
                    .font(.system(size: 10, weight: .black)).tracking(1.1)
                Spacer()
                Text("\(files.count) files").font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(.cyan)
            }
            Text("Matching files are grouped by filename. Open any companion to inspect it; originals remain unchanged until an editor explicitly saves a copy.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
            ForEach(files) { file in
                NavigationLink {
                    GenericAssetInspectorView(fileURL: file.url)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: file.url.standardizedFileURL == currentURL.standardizedFileURL ? "checkmark.circle.fill" : "doc.text.magnifyingglass")
                            .foregroundStyle(file.url.standardizedFileURL == currentURL.standardizedFileURL ? .green : .cyan)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.url.lastPathComponent).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                            Text(file.role).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(file.url.pathExtension.uppercased()).font(.system(size: 9, weight: .bold, design: .monospaced)).foregroundStyle(.secondary)
                        Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                    }
                    .padding(9).background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14).background(.cyan.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
    }
}

struct ModFormatControlCenterView: View {
    let fileURL: URL
    @Environment(\.dismiss) private var dismiss
    private var ext: String { fileURL.pathExtension.lowercased() }
    private var category: (String, String, String) {
        switch ext {
        case "ydr", "ydd", "yft": return ("3D / CHARACTER", "GTA RAGE drawable, dictionary, or fragment", "Native geometry, skeleton, shader, and physics rewriting is not yet available. File is preserved byte-for-byte.")
        case "ytd", "dds", "png", "tga", "jpg", "jpeg": return ("TEXTURES", "Texture dictionary or image resource", "YTD editing is available through the existing texture editor; DDS preview supports only listed decode formats. Full BC texture re-encoding is not yet available.")
        case "ybn", "ytyp", "ymap", "ynv": return ("WORLD / COLLISION", "Collision, archetype, map, or navigation resource", "Resource inspection and preservation only. Native GTA resource serialization is not yet available.")
        case "ycd", "ymt", "ypt": return ("ANIMATION / METADATA / EFFECTS", "Animation, character metadata, or particle resource", "Binary resource editing and recompilation are not yet available.")
        case "asi", "dll", "lua", "cs", "js", "ini", "cfg": return ("SCRIPT / SCRIPT HOOK", "Plugin binary, script, or configuration", "Text scripts and configuration can be inspected/edited when UTF-8. ASI/DLL binaries cannot execute or be recompiled on iOS; the app preserves them and their dependencies.")
        case "rpf", "oiv", "zip", "7z", "rar": return ("ARCHIVES / INSTALL PACKAGES", "Game archive or mod package", "ZIP-family archive workflows and unencrypted RPF7 support are available within documented limits. Encrypted RPF and arbitrary installers are not modified.")
        case "awc", "rel", "wav", "ogg", "mp3": return ("AUDIO", "Audio or Rockstar audio container", "No audio bank parser or GTA audio compiler is currently installed. Original bytes can be retained and exported.")
        default: return ("GENERAL MOD FILE", "Imported game/mod asset", "Format-specific parsing is required before changing internal data. The original file remains intact.")
        }
    }
    var body: some View {
        NavigationStack {
            List {
                Section("Detected family") {
                    Text(category.0).font(.caption.bold()).foregroundStyle(.cyan)
                    Text(category.1).font(.headline)
                    LabeledContent("File", value: fileURL.lastPathComponent)
                    LabeledContent("Extension", value: ext.isEmpty ? "(none)" : ".\(ext)")
                    if let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey]) {
                        LabeledContent("Size", value: ByteCountFormatter.string(fromByteCount: Int64(values.fileSize ?? 0), countStyle: .file))
                    }
                }
                Section("Available controls") {
                    Label("Automatic type detection", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Label("Original-file preservation", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    Label("Export / share original", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    if ["ini", "cfg", "xml", "meta", "json", "txt", "lua", "cs", "js"].contains(ext) {
                        Label("UTF-8 source/config editing", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    }
                    if ext == "ytd" { Label("Existing YTD texture workflow", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                    if ext == "rpf" { Label("Unencrypted RPF7 reader / OPEN writer", systemImage: "checkmark.circle.fill").foregroundStyle(.green) }
                }
                Section("Build / recompile status") {
                    Text(category.2).font(.footnote).foregroundStyle(.secondary)
                    Text("There is no safe universal 'shrink/recompile any mod' switch. Compression, resource pointer relocation, texture block encoding, script compilation, and RPF encryption are different format-specific operations. Unsupported options are deliberately not offered as if they worked.")
                        .font(.footnote)
                }
            }
            .navigationTitle("Mod Control Center")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
