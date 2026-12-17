import SwiftUI
import Foundation
import UniformTypeIdentifiers
import LibArchive
import ZIPFoundation

private struct ArchiveItem: Identifiable, Sendable {
    let id: UUID
    let path: String
    let size: Int64
    let kind: String
    let encrypted: Bool
    let rpfIndex: Int? = nil
}

/// Import destination for archives and raw RPF files handed off by Files / Open In.
/// Archive extraction is performed by libarchive's safe disk writer; ZIP output is written by ZIPFoundation.
struct ImportedFileWorkspaceView: View {
    let sourceURL: URL
    var forceRPF: Bool = false
    var onOpenFile: (URL) -> Void = { _ in }

    @Environment(\.dismiss) private var dismiss
    @State private var stagedURL: URL?
    @State private var entries: [ArchiveItem] = []
    @State private var extractedURL: URL?
    @State private var rebuiltURL: URL?
    @State private var isBusy = false
    @State private var status = "Preparing import…"
    @State private var errorMessage: String?
    @State private var rpfHeader = ""
    @State private var rpfSignatureValid = false
    @State private var rpfEncryptionLabel = ""
    @State private var oivManifestPresent = false
    @State private var showSlimmer = false
    @State private var showTexturePipeline = false

    private var isRPF: Bool { forceRPF || sourceURL.pathExtension.lowercased() == "rpf" }
    private var isOIV: Bool { sourceURL.pathExtension.lowercased() == "oiv" }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(red: 0.035, green: 0.045, blue: 0.06).ignoresSafeArea()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        header
                        if isRPF {
                            rpfInspector
                        } else {
                            archiveInspector
                        }
                    }
                    .padding(18)
                }
            }
            .navigationTitle("Imported File")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await prepareImport() }
            .sheet(isPresented: $showSlimmer) {
                if let stagedURL { ModSlimmerView(sourceURL: stagedURL) }
            }
            .sheet(isPresented: $showTexturePipeline) {
                if let stagedURL { RPFPipelineView(sourceURL: stagedURL) }
            }
            .alert("Import failed", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "Unknown error")
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Image(systemName: isRPF ? "shippingbox.fill" : "archivebox.fill")
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(.cyan)
                    .frame(width: 52, height: 52)
                    .background(.cyan.opacity(0.12), in: RoundedRectangle(cornerRadius: 15))
                VStack(alignment: .leading, spacing: 4) {
                    Text(sourceURL.lastPathComponent)
                        .font(.system(size: 16, weight: .bold))
                        .lineLimit(2)
                    Text(isRPF ? "GTA V RPF resource" : "Archive workspace")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.white.opacity(0.5))
                }
            }
            Text(status)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.cyan)
        }
        .padding(15)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 18))
    }

    @ViewBuilder private var archiveInspector: some View {
        if isBusy && entries.isEmpty {
            ProgressView("Reading archive contents…")
                .tint(.cyan)
                .frame(maxWidth: .infinity)
                .padding(28)
        } else if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("CONTENTS")
                        .font(.system(size: 10, weight: .black)).tracking(2)
                        .foregroundStyle(.white.opacity(0.45))
                    Spacer()
                    Text("\(entries.count) entries")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.cyan)
                }
                ForEach(entries) { entry in
                    HStack(spacing: 10) {
                        Image(systemName: entry.kind.lowercased().contains("directory") ? "folder.fill" : "doc.fill")
                            .foregroundStyle(.cyan.opacity(0.8))
                        VStack(alignment: .leading, spacing: 3) {
                            Text(entry.path)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .lineLimit(2)
                            Text(entry.kind + (entry.encrypted ? " • encrypted" : ""))
                                .font(.system(size: 9))
                                .foregroundStyle(entry.encrypted ? .orange : .white.opacity(0.38))
                        }
                        Spacer(minLength: 4)
                        VStack(alignment: .trailing, spacing: 5) {
                            Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.45))
                            if entry.kind.lowercased().contains("regular") {
                                Button {
                                    Task { await openArchiveEntry(entry) }
                                } label: {
                                    Label("Open", systemImage: "arrow.up.right.square")
                                        .font(.system(size: 10, weight: .bold))
                                }
                                .buttonStyle(.bordered)
                                .tint(.cyan)
                                .disabled(isBusy || entry.encrypted || entry.size > 128 * 1024 * 1024 || !Self.isSafeArchivePath(entry.path))
                            }
                        }
                    }
                    .padding(10)
                    .background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .padding(14)
            .background(.white.opacity(0.04), in: RoundedRectangle(cornerRadius: 16))

            Button {
                Task { await extractArchive() }
            } label: {
                Label(extractedURL == nil ? "Extract all files" : "Extract again", systemImage: "arrow.down.doc.fill")
                    .font(.system(size: 14, weight: .bold))
                    .frame(maxWidth: .infinity)
                    .padding(14)
                    .background(.cyan, in: RoundedRectangle(cornerRadius: 13))
                    .foregroundStyle(.black)
            }
            .disabled(isBusy || entries.contains(where: \.encrypted))

            Button {
                showSlimmer = true
            } label: {
                Label("Slim mod for GTA V (smaller copy)", systemImage: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 14, weight: .bold))
                    .frame(maxWidth: .infinity)
                    .padding(14)
                    .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 13))
            }
            .disabled(isBusy || stagedURL == nil || entries.contains(where: \.encrypted))

            if entries.contains(where: \.encrypted) {
                Text("This archive contains encrypted entries. Password entry is not implemented in this build.")
                    .font(.system(size: 11)).foregroundStyle(.orange)
            }

            if let extractedURL {
                VStack(alignment: .leading, spacing: 10) {
                    Label("Extracted into app workspace", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.system(size: 12, weight: .semibold))
                    Text(extractedURL.lastPathComponent)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.5))
                    NavigationLink("Fit textures to memory budget") { MemoryFitView(folder: extractedURL) }
                    Button {
                        Task { await rebuildAsZIP() }
                    } label: {
                        Label(isOIV ? "Repackage OIV container" : "Rebuild as ZIP", systemImage: "hammer.fill")
                            .font(.system(size: 13, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding(13)
                            .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                    }
                    .disabled(isBusy || (isOIV && !oivManifestPresent))
                    if isOIV && !oivManifestPresent {
                        Text("Repackaging is disabled because no assembly.xml manifest was found. This may not be a valid OpenIV package.")
                            .font(.system(size: 10)).foregroundStyle(.orange)
                    }
                    if let rebuiltURL {
                        SaveToFilesButton(title: "Save rebuilt archive to Files", filename: rebuiltURL.lastPathComponent, source: .file(rebuiltURL))
                        ShareLink(item: rebuiltURL) {
                            Label("Export rebuilt archive", systemImage: "square.and.arrow.up")
                                .font(.system(size: 13, weight: .bold))
                                .frame(maxWidth: .infinity)
                                .padding(13)
                                .background(.green.opacity(0.16), in: RoundedRectangle(cornerRadius: 12))
                        }
                    }
                }
                .padding(14)
                .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 16))
            }
        } else if !isBusy {
            VStack(spacing: 8) {
                Image(systemName: "archivebox").font(.system(size: 28)).foregroundStyle(.white.opacity(0.35))
                Text("No archive entries").font(.system(size: 15, weight: .bold))
                Text("The file was handed to YTD Studio, but its archive structure could not be read.")
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.5)).multilineTextAlignment(.center)
            }.frame(maxWidth: .infinity).padding(28)
        }
    }

    private var rpfInspector: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(rpfSignatureValid ? "RPF7 signature verified" : "RPF extension received; signature not verified", systemImage: rpfSignatureValid ? "checkmark.seal.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .bold)).foregroundStyle(rpfSignatureValid ? .green : .orange)
            Button {
                showTexturePipeline = true
            } label: {
                Label("Optimize YTD textures (incl. nested RPFs)", systemImage: "wand.and.stars").frame(maxWidth: .infinity).padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent).tint(.cyan)
            .disabled(stagedURL == nil)
            Text("Opens every nested archive, reduces selected YTD textures, rebuilds and validates each archive, and exports a new file. Archives with GTA V's own \"7FPR\" header and with \"RPF7\" header bytes are both opened.")
                .font(.system(size: 10)).foregroundStyle(.white.opacity(0.55))
            Text("RPF7 is a GTA V archive with a dedicated table of contents. YTD Studio now parses unencrypted NONE/OPEN archives, builds the directory tree, and opens supported entries individually.")
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.7))
            Text("TOC encryption: \(rpfEncryptionLabel.isEmpty ? "Checking…" : rpfEncryptionLabel) • \(entries.count) entries")
                .font(.system(size: 10, weight: .semibold, design: .monospaced)).foregroundStyle(.cyan)
            if !entries.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    Text("RPF7 DIRECTORY TREE").font(.system(size: 9, weight: .black)).tracking(1.4).foregroundStyle(.white.opacity(0.45))
                    ForEach(entries) { entry in
                        HStack(spacing: 8) {
                            Image(systemName: entry.kind == "Directory" ? "folder.fill" : (entry.kind.contains("resource") ? "shippingbox" : "doc"))
                                .foregroundStyle(.cyan)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(entry.path).font(.system(size: 10, weight: .medium, design: .monospaced)).lineLimit(2)
                                Text(entry.kind + (entry.encrypted ? " • encrypted" : ""))
                                    .font(.system(size: 9)).foregroundStyle(entry.encrypted ? .orange : .white.opacity(0.42))
                            }
                            Spacer(minLength: 4)
                            if entry.kind != "Directory" {
                                Button("Open") { Task { await openArchiveEntry(entry) } }
                                    .font(.system(size: 10, weight: .bold)).buttonStyle(.bordered).tint(.cyan)
                                    .disabled(isBusy || entry.encrypted || entry.size <= 0 || entry.size > 128 * 1024 * 1024)
                            }
                        }.padding(8).background(.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 9))
                    }
                }.padding(12).background(.black.opacity(0.22), in: RoundedRectangle(cornerRadius: 12))
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("HEADER BYTES")
                    .font(.system(size: 9, weight: .black)).tracking(1.5).foregroundStyle(.white.opacity(0.4))
                Text(rpfHeader.isEmpty ? "Reading…" : rpfHeader)
                    .font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.black.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
            Text("Supported now: unencrypted NONE/OPEN TOC parsing, directory browsing, unencrypted binary extraction (raw DEFLATE when flagged), and raw RSC7 resource extraction when size and signature validate. Editing existing archives (including nested archives) is available through \"Optimize YTD textures\". AES/NG TOCs and encrypted members are not supported.")
                .font(.system(size: 11)).foregroundStyle(.orange)
        }
        .padding(15)
        .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 16))
    }

    @MainActor private func prepareImport() async {
        guard stagedURL == nil else { return }
        isBusy = true
        do {
            let source = sourceURL
            let inspectRPF = isRPF
            let result = try await Task.detached(priority: .userInitiated) { () throws -> (URL, [ArchiveItem], String, String) in
                let staged = try Self.stageFile(source, maximumBytes: inspectRPF ? 4_294_966_784 : 1_073_741_824)
                if inspectRPF {
                    let headerData = try Self.readHeader(staged)
                    let header = headerData.map { String(format: "%02X", $0) }.joined(separator: " ")
                    let reader = try RPF7ArchiveReader(url: staged)
                    let mapped = reader.entries.map { item in
                        ArchiveItem(id: UUID(), path: item.path,
                                    size: Int64(min(item.storedSize ?? 0, UInt64(Int64.max))),
                                    kind: item.kind == .directory ? "Directory" : (item.kind == .resource ? "RSC7 resource file" : "Regular binary file"),
                                    encrypted: item.encrypted)
                    }
                    return (staged, mapped, header, reader.encryptionLabel)
                }
                let rawEntries = try ArchiveReader().entries(at: staged)
                let mapped = rawEntries.map { item in
                    ArchiveItem(id: UUID(), path: item.path, size: item.size,
                                kind: String(describing: item.fileType),
                                encrypted: item.isDataEncrypted || item.isMetadataEncrypted)
                }
                return (staged, mapped, "", "")
            }.value
            stagedURL = result.0
            entries = result.1
            rpfHeader = result.2
            rpfEncryptionLabel = result.3
            rpfSignatureValid = result.2.hasPrefix("52 50 46 37")
            status = isRPF ? (rpfSignatureValid ? "RPF7 TOC parsed • \(entries.count) entries indexed" : "RPF header signature mismatch") : "Archive opened • \(entries.count) entries indexed"
        } catch {
            if isRPF {
                if let header = try? Self.readHeader(sourceURL) {
                    rpfHeader = header.map { String(format: "%02X", $0) }.joined(separator: " ")
                    rpfSignatureValid = header.starts(with: Data("RPF7".utf8)) || header.starts(with: Data("7FPR".utf8))
                }
            }
            errorMessage = error.localizedDescription
            status = "Import could not be completed"
        }
        isBusy = false
    }

    @MainActor private func extractArchive() async {
        guard let stagedURL else { return }
        let expanded = entries.reduce(Int64(0)) { partial, item in
            let (sum, overflow) = partial.addingReportingOverflow(max(0, item.size))
            return overflow ? Int64.max : sum
        }
        guard entries.count <= 25_000, expanded <= 1_073_741_824,
              entries.allSatisfy({
                  $0.size >= 0 && $0.size <= 536_870_912 && !$0.encrypted && Self.isSafeArchivePath($0.path) &&
                  ($0.kind.lowercased().contains("regular") || $0.kind.lowercased().contains("directory"))
              }) else {
            errorMessage = "Archive rejected by safety checks: too many entries, excessive expanded size, encrypted entries, unsafe paths, links, or an oversized member."
            return
        }
        isBusy = true
        status = "Extracting archive safely…"
        do {
            let source = stagedURL
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("YTDStudio-Extract-\(UUID().uuidString)", isDirectory: true)
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                try ArchiveReader().extract(
                    source,
                    to: destination,
                    options: [.safeWrites, .noOverwrite],
                    permissionMode: .normalized
                )
            }.value
            extractedURL = destination
            rebuiltURL = nil
            oivManifestPresent = Self.containsOIVManifest(in: destination)
            status = "Extraction complete • original archive preserved"
        } catch {
            errorMessage = error.localizedDescription
            status = "Extraction failed • source archive unchanged"
        }
        isBusy = false
    }

    @MainActor private func openArchiveEntry(_ entry: ArchiveItem) async {
        guard let stagedURL else { return }
        let isOpenable = entry.kind.lowercased().contains("regular") || entry.kind.lowercased().contains("resource")
        guard isOpenable, !entry.encrypted,
              entry.size > 0, entry.size <= 128 * 1024 * 1024,
              Self.isSafeArchivePath(entry.path) else {
            errorMessage = "This entry cannot be opened safely. Extract the archive to inspect large files or unsupported entry types."
            return
        }
        isBusy = true
        status = "Opening \(entry.path)…"
        do {
            let archive = stagedURL
            let isRPFArchive = isRPF
            let outputURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("YTDStudio-Entry-\(UUID().uuidString)-\(URL(fileURLWithPath: entry.path).lastPathComponent)")
            try await Task.detached(priority: .userInitiated) {
                let data: Data
                if isRPFArchive {
                    guard let index = entry.rpfIndex else { throw NSError(domain: "YTDStudio.RPF7", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing RPF entry index."]) }
                    data = try RPF7ArchiveReader(url: archive).extract(entryIndex: index)
                } else {
                    data = try ArchiveReader().data(forEntryPath: entry.path, in: archive)
                }
                guard data.count <= 128 * 1024 * 1024 else {
                    throw NSError(domain: "YTDStudio.Archive", code: 10, userInfo: [NSLocalizedDescriptionKey: "Selected archive entry exceeds the 128 MiB in-app open limit. Extract the full archive instead."])
                }
                try data.write(to: outputURL, options: .atomic)
            }.value
            status = "Opened archive entry • original archive preserved"
            isBusy = false
            onOpenFile(outputURL)
        } catch {
            errorMessage = error.localizedDescription
            status = "Could not open archive entry"
            isBusy = false
        }
    }

    @MainActor private func rebuildAsZIP() async {
        guard let extractedURL else { return }
        if isOIV && !Self.containsOIVManifest(in: extractedURL) {
            errorMessage = "Cannot repackage this as OIV: assembly.xml was not found in the extracted package."
            return
        }
        isBusy = true
        status = "Rebuilding archive…"
        do {
            let outputName = sourceURL.deletingPathExtension().lastPathComponent + "-rebuilt-\(String(UUID().uuidString.prefix(8)))" + (isOIV ? ".oiv" : ".zip")
            let output = FileManager.default.temporaryDirectory.appendingPathComponent(outputName)
            try? FileManager.default.removeItem(at: output)
            let input = extractedURL
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.zipItem(at: input, to: output, shouldKeepParent: false, compressionMethod: .deflate)
            }.value
            rebuiltURL = output
            status = isOIV ? "ZIP-based OIV container rebuilt • verify manifest and install paths" : "ZIP archive rebuilt and ready to export"
        } catch {
            errorMessage = error.localizedDescription
            status = "Rebuild failed"
        }
        isBusy = false
    }

    nonisolated private static func isSafeArchivePath(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0") else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    nonisolated private static func containsOIVManifest(in directory: URL) -> Bool {
        let rootManifest = directory.appendingPathComponent("assembly.xml")
        if FileManager.default.fileExists(atPath: rootManifest.path) { return true }
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isRegularFileKey]) else { return false }
        for case let url as URL in enumerator where url.lastPathComponent.lowercased() == "assembly.xml" {
            return true
        }
        return false
    }

    nonisolated private static func readHeader(_ source: URL) throws -> Data {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var readError: Error?
        var header = Data()
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordinationError) { coordinated in
            do {
                let handle = try FileHandle(forReadingFrom: coordinated)
                defer { try? handle.close() }
                header = try handle.read(upToCount: 16) ?? Data()
            } catch { readError = error }
        }
        if let coordinationError { throw coordinationError }
        if let readError { throw readError }
        guard !header.isEmpty else { throw NSError(domain: "YTDStudio.Import", code: 4, userInfo: [NSLocalizedDescriptionKey: "The selected RPF file is empty or unreadable."]) }
        return header
    }

    nonisolated private static func stageFile(_ source: URL, maximumBytes: Int64 = 1_073_741_824) throws -> URL {
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("YTDStudio-Import-\(UUID().uuidString)-\(source.lastPathComponent)")
        var coordinationError: NSError?
        var copyError: Error?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordinationError) { coordinated in
            do {
                let values = try coordinated.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true else { throw NSError(domain: "YTDStudio.Import", code: 1, userInfo: [NSLocalizedDescriptionKey: "Choose a file, not a folder."]) }
                guard let size = values.fileSize, size > 0, Int64(size) <= maximumBytes else {
                    throw NSError(domain: "YTDStudio.Import", code: 2, userInfo: [NSLocalizedDescriptionKey: "The selected archive exceeds the supported staging size for this format."])
                }
                try FileManager.default.copyItem(at: coordinated, to: destination)
            } catch { copyError = error }
        }
        if let coordinationError { throw coordinationError }
        if let copyError { throw copyError }
        guard FileManager.default.fileExists(atPath: destination.path) else {
            throw NSError(domain: "YTDStudio.Import", code: 3, userInfo: [NSLocalizedDescriptionKey: "The Files provider did not supply a readable file."])
        }
        return destination
    }
}
