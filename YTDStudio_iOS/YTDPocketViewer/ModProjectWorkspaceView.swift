import SwiftUI
import CryptoKit
import UniformTypeIdentifiers

private struct ModProjectManifest: Codable {
    var schemaVersion = 1
    var id: UUID
    var name: String
    var createdAt: Date
    var updatedAt: Date
    var assets: [ModProjectAsset] = []
}
private struct ModProjectAsset: Codable, Identifiable {
    var id: UUID
    var filename: String
    var relativeOriginal: String
    var relativeWorking: String
    var originalSHA256: String
    var workingSHA256: String
    var importedAt: Date
}

/// Reversible, file-backed project vault. Original and working copies are kept separately.
struct ModProjectWorkspaceView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var projectName = "My GTA V Mod"
    @State private var projectURL: URL?
    @State private var manifest: ModProjectManifest?
    @State private var showImporter = false
    @State private var importModeReplace: UUID?
    @State private var status: String?
    @State private var availableProjects: [(String, URL)] = []
    @State private var selectedExportURL: URL?
    @State private var builtRPFURL: URL?
    @State private var isBuildingRPF = false
    @State private var error: String?

    private var root: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("YTDStudioProjects", isDirectory: true) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                if let manifest, let projectURL {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(manifest.name).font(.title3.bold())
                        Text("\(manifest.assets.count) managed assets • originals protected • versioned working copies")
                            .font(.caption).foregroundStyle(.secondary)
                        Text("RPF build creates an unencrypted OPEN archive with stored binary members and raw RSC7 resources. It does not encrypt AES/NG or guarantee compatibility with every GTA loader.")
                            .font(.system(size: 10)).foregroundStyle(.orange)
                        HStack {
                            Button { importModeReplace = nil; showImporter = true } label: { Label("Import assets", systemImage: "plus") }.buttonStyle(.borderedProminent)
                            Button { buildRPF7() } label: { Label(isBuildingRPF ? "Building…" : "Build RPF7", systemImage: "shippingbox") }
                                .buttonStyle(.bordered).disabled(isBuildingRPF || manifest.assets.isEmpty)
                            ShareLink(item: projectURL) { Label("Share project folder", systemImage: "square.and.arrow.up") }.buttonStyle(.bordered)
                        }
                    }
                    List {
                        ForEach(manifest.assets) { asset in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(asset.filename).font(.system(size: 13, weight: .semibold))
                                Text("Original SHA-256: \(asset.originalSHA256.prefix(16))…")
                                    .font(.system(size: 9, design: .monospaced)).foregroundStyle(.secondary)
                                HStack {
                                    Button("Export working") { export(asset) }.buttonStyle(.bordered)
                                    Button("Replace working") { importModeReplace = asset.id; showImporter = true }.buttonStyle(.bordered)
                                    Button("Restore original", role: .destructive) { restore(asset) }.buttonStyle(.bordered)
                                }.font(.system(size: 10))
                            }.padding(.vertical, 4)
                        }
                    }.listStyle(.plain)
                } else {
                    Text("Create a mod project").font(.title2.bold())
                    Text("Every imported asset gets an immutable original and a separate working copy. Restore and compare checksums at any time.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    TextField("Project name", text: $projectName).textFieldStyle(.roundedBorder)
                    Button { createProject() } label: { Label("Create project", systemImage: "folder.badge.plus").frame(maxWidth: .infinity) }
                        .buttonStyle(.borderedProminent)
                    if !availableProjects.isEmpty {
                        Text("OPEN EXISTING PROJECT").font(.caption.bold()).foregroundStyle(.secondary)
                        ForEach(availableProjects.indices, id: \.self) { index in
                            Button(availableProjects[index].0) { openProject(availableProjects[index].1) }.buttonStyle(.bordered)
                        }
                    }
                }
                if let selectedExportURL {
                    ShareLink(item: selectedExportURL) { Label("Share working asset", systemImage: "square.and.arrow.up") }.buttonStyle(.borderedProminent)
                }
                if let builtRPFURL {
                    ShareLink(item: builtRPFURL) { Label("Share built OPEN RPF7 archive", systemImage: "square.and.arrow.up") }.buttonStyle(.borderedProminent)
                }
                if let status { Text(status).font(.footnote).foregroundStyle(.green) }
                Spacer(minLength: 0)
            }.padding()
            .navigationTitle("Mod Projects").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } } }
            .onChange(of: showImporter) { isShown in
                guard isShown else { return }
                showImporter = false
                // Same copy-into-app picker as the rest of the app (no in-place provider URLs).
                ModDocumentPicker.present(multiple: true) { urls in
                    for url in urls {
                        do { try importAsset(url) } catch { self.error = error.localizedDescription }
                        if ImportStager.isInsideTemporaryDirectory(url) { try? FileManager.default.removeItem(at: url) }
                    }
                }
            }
            .task { refreshProjects() }
            .alert("Project error", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK", role: .cancel) {} } message: { Text(error ?? "Unknown error") }
        }
    }
    private func createProject() {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let id = UUID(), folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("Originals", isDirectory: true), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: folder.appendingPathComponent("Working", isDirectory: true), withIntermediateDirectories: true)
            let value = ModProjectManifest(id: id, name: projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled Mod" : projectName, createdAt: Date(), updatedAt: Date())
            projectURL = folder; manifest = value; try save(value, in: folder); status = "Project created. Import assets to begin."
        } catch { self.error = error.localizedDescription }
    }
    private func importAsset(_ source: URL) throws {
        guard let folder = projectURL, var value = manifest else { throw NSError(domain: "YTDProject", code: 1, userInfo: [NSLocalizedDescriptionKey: "Create a project first."]) }
        let scoped = source.startAccessingSecurityScopedResource(); defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let id = importModeReplace ?? UUID(); importModeReplace = nil
        let safeName = source.lastPathComponent.replacingOccurrences(of: "/", with: "_")
        let existing = value.assets.first(where: { $0.id == id })
        let originalRel = existing?.relativeOriginal ?? "Originals/\(id.uuidString)_\(safeName)"
        let workingRel = existing?.relativeWorking ?? "Working/\(id.uuidString)_\(safeName)"
        let original = folder.appendingPathComponent(originalRel), working = folder.appendingPathComponent(workingRel)
        if !FileManager.default.fileExists(atPath: original.path) { try FileManager.default.copyItem(at: source, to: original) }
        if FileManager.default.fileExists(atPath: working.path) {
            let backup = working.appendingPathExtension("backup-\(Int(Date().timeIntervalSince1970))")
            try FileManager.default.copyItem(at: working, to: backup); try FileManager.default.removeItem(at: working)
        }
        try FileManager.default.copyItem(at: source, to: working)
        let originalHash = try hash(original), workingHash = try hash(working)
        if let index = value.assets.firstIndex(where: { $0.id == id }) {
            value.assets[index].workingSHA256 = workingHash
            value.assets[index].filename = safeName
        } else {
            value.assets.append(ModProjectAsset(id: id, filename: safeName, relativeOriginal: originalRel, relativeWorking: workingRel,
                                                originalSHA256: originalHash, workingSHA256: workingHash, importedAt: Date()))
        }
        value.updatedAt = Date(); try save(value, in: folder); manifest = value
        status = "Imported \(safeName). Original preserved; working copy ready."
    }
    private func restore(_ asset: ModProjectAsset) {
        do {
            guard let folder = projectURL, var value = manifest else { return }
            let source = folder.appendingPathComponent(asset.relativeOriginal), target = folder.appendingPathComponent(asset.relativeWorking)
            let backup = target.appendingPathExtension("before-restore-\(Int(Date().timeIntervalSince1970))")
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: target, to: backup); try FileManager.default.removeItem(at: target) }
            try FileManager.default.copyItem(at: source, to: target)
            if let i = value.assets.firstIndex(where: { $0.id == asset.id }) { value.assets[i].workingSHA256 = try hash(target) }
            value.updatedAt = Date(); try save(value, in: folder); manifest = value; status = "Restored \(asset.filename) from protected original."
        } catch { self.error = error.localizedDescription }
    }
    private func export(_ asset: ModProjectAsset) {
        guard let folder = projectURL else { return }
        let url = folder.appendingPathComponent(asset.relativeWorking)
        selectedExportURL = url
        status = "Working asset selected for sharing."
    }
    private func refreshProjects() {
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let folders = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])
            availableProjects = folders.compactMap { folder in
                let manifestURL = folder.appendingPathComponent("project.json")
                guard let data = try? Data(contentsOf: manifestURL),
                      let decoded = try? JSONDecoder.projectDecoder.decode(ModProjectManifest.self, from: data) else { return nil }
                return (decoded.name, folder)
            }
        } catch { self.error = error.localizedDescription }
    }
    private func openProject(_ folder: URL) {
        do {
            let data = try Data(contentsOf: folder.appendingPathComponent("project.json"))
            let decoded = try JSONDecoder.projectDecoder.decode(ModProjectManifest.self, from: data)
            projectURL = folder; manifest = decoded; status = "Opened project."
        } catch { self.error = error.localizedDescription }
    }
    private func buildRPF7() {
        guard let folder = projectURL, let manifest, !manifest.assets.isEmpty else { return }
        let files = manifest.assets.map { asset in
            RPF7WriteFile(path: asset.filename, sourceURL: folder.appendingPathComponent(asset.relativeWorking))
        }
        let output = FileManager.default.temporaryDirectory.appendingPathComponent("YTDStudio_\(manifest.name.replacingOccurrences(of: "/", with: "_"))_\(UUID().uuidString.prefix(8)).rpf")
        isBuildingRPF = true; status = "Building unencrypted OPEN RPF7 archive…"
        Task {
            do {
                let result = try await Task.detached(priority: .userInitiated) {
                    try RPF7ArchiveWriter.write(files: files, to: output)
                    return output
                }.value
                builtRPFURL = result; status = "OPEN RPF7 archive built. Verify loader compatibility before installation."
            } catch { self.error = error.localizedDescription; status = "RPF7 build failed; project originals remain unchanged." }
            isBuildingRPF = false
        }
    }
    private func hash(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        var hasher = SHA256()
        while true { let chunk = try handle.read(upToCount: 1_048_576) ?? Data(); if chunk.isEmpty { break }; hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
    private func save(_ value: ModProjectManifest, in folder: URL) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(value).write(to: folder.appendingPathComponent("project.json"), options: .atomic)
    }
}

private extension JSONDecoder {
    static var projectDecoder: JSONDecoder { let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601; return decoder }
}
