import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Safe fallback inspector for assets that have not yet received a format-specific editor.
/// It deliberately exposes metadata and a bounded preview instead of pretending unknown
/// binary formats are editable.
struct GenericAssetInspectorView: View {
    let fileURL: URL

    @Environment(\.dismiss) private var dismiss
    @State private var image: UIImage?
    @State private var textPreview: String?
    @State private var headerHex = ""
    @State private var byteCount: Int64 = 0
    @State private var errorMessage: String?
    @State private var detection: AssetDetectionResult?
    @State private var showModelWorkshop = false
    @State private var showMetadataEditor = false
    @State private var ddsDetails: String?
    @State private var characterFiles: [CharacterAssetCompanion] = []
    @State private var showModControlCenter = false
    @State private var showTextureOptimizer = false
    @State private var engineReport: ModFileReport?

    private var ext: String { fileURL.pathExtension.lowercased() }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    headerSection
                    detectionSection
                    engineSection
                    characterSection
                    textureActionSection
                    modControlButton
                    previewSection
                    modelActionSection
                    metadataActionSection
                    ddsSection
                    fileDetailsSection
                    Text(footerDescription)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange.opacity(0.9))
                    ShareLink(item: fileURL) {
                        Label("Export / Share original file", systemImage: "square.and.arrow.up")
                            .font(.system(size: 13, weight: .bold))
                            .frame(maxWidth: .infinity)
                            .padding(14)
                            .background(.cyan, in: RoundedRectangle(cornerRadius: 12))
                            .foregroundStyle(.black)
                    }
                }
                .padding(16)
            }
            .background(Color(red: 0.035, green: 0.045, blue: 0.06).ignoresSafeArea())
            .navigationTitle("Asset Details")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .task { loadPreview(); await loadEngineReport() }
            .sheet(isPresented: $showModelWorkshop) { ModelWorkshopView(initialURL: fileURL) }
            .sheet(isPresented: $showMetadataEditor) { MetadataResourceEditorView(fileURL: fileURL) }
            .sheet(isPresented: $showModControlCenter) { ModFormatControlCenterView(fileURL: fileURL) }
            .sheet(isPresented: $showTextureOptimizer) { TextureOptimizationView(sourceURL: fileURL) }
            .alert("Could not inspect file", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "Unknown error")
            }
        }
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("ASSET INSPECTOR", systemImage: "doc.text.magnifyingglass")
                .font(.system(size: 10, weight: .black)).tracking(1.7)
                .foregroundStyle(.cyan)
            Text(fileURL.lastPathComponent)
                .font(.system(size: 18, weight: .bold))
                .textSelection(.enabled)
            Text(capabilityDescription)
                .font(.system(size: 12)).foregroundStyle(.white.opacity(0.58))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 16))
    }

    @ViewBuilder private var detectionSection: some View {
        if let detection {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("FORMAT DETECTION")
                        .font(.system(size: 10, weight: .black)).tracking(1.4)
                        .foregroundStyle(.white.opacity(0.45))
                    Spacer()
                    Text(detection.confidence.rawValue.uppercased())
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(detection.confidence == .signatureVerified ? .green : .orange)
                }
                Text(detection.displayName).font(.system(size: 15, weight: .bold))
                Text(detection.explanation)
                    .font(.system(size: 11)).foregroundStyle(.white.opacity(0.68))
            }
            .padding(15)
            .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    @ViewBuilder private var characterSection: some View {
        if CharacterAssetSetDetector.isCharacterResource(ext) {
            CharacterAssetSetPanel(files: characterFiles, currentURL: fileURL)
        }
    }

    @ViewBuilder private var textureActionSection: some View {
        if ["png", "jpg", "jpeg", "tif", "tiff", "bmp", "gif", "heic", "heif"].contains(ext) {
            Button { showTextureOptimizer = true } label: {
                Label("Optimize Texture / Image", systemImage: "arrow.down.right.and.arrow.up.left")
                    .font(.system(size: 13, weight: .bold))
                    .frame(maxWidth: .infinity).padding(13)
                    .background(.cyan, in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.black)
            }
        }
    }

    private var modControlButton: some View {
        Button { showModControlCenter = true } label: {
            Label("Open Mod Control Center", systemImage: "slider.horizontal.3")
                .font(.system(size: 13, weight: .bold))
                .frame(maxWidth: .infinity).padding(13)
                .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
        }
    }

    @ViewBuilder private var previewSection: some View {
        if let image {
            VStack(alignment: .leading, spacing: 8) {
                Text("IMAGE PREVIEW")
                    .font(.system(size: 10, weight: .black)).tracking(1.4)
                    .foregroundStyle(.white.opacity(0.45))
                Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 340)
                    .frame(maxWidth: .infinity).padding(12)
                    .background { checkerboard.clipShape(RoundedRectangle(cornerRadius: 12)) }
            }
        }
        if let textPreview {
            VStack(alignment: .leading, spacing: 8) {
                Text("TEXT PREVIEW")
                    .font(.system(size: 10, weight: .black)).tracking(1.4)
                    .foregroundStyle(.white.opacity(0.45))
                ScrollView(.horizontal) {
                    Text(textPreview).font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12).background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    @ViewBuilder private var modelActionSection: some View {
        if ["obj", "dae", "scn", "usdz", "stl", "ply"].contains(ext) {
            Button { showModelWorkshop = true } label: {
                Label("Open in 3D Model Workshop", systemImage: "cube.transparent")
                    .font(.system(size: 13, weight: .bold))
                    .frame(maxWidth: .infinity).padding(14)
                    .background(.cyan, in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.black)
            }
        }
    }

    @ViewBuilder private var metadataActionSection: some View {
        if ["xml", "meta", "ini", "cfg", "json", "txt", "dat", "ymt", "mtl", "lua", "cs", "js"].contains(ext) {
            Button { showMetadataEditor = true } label: {
                Label("Open Metadata Editor", systemImage: "chevron.left.forwardslash.chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .frame(maxWidth: .infinity).padding(14)
                    .background(.cyan, in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.black)
            }
        }
    }

    @ViewBuilder private var ddsSection: some View {
        if let ddsDetails {
            Text(ddsDetails).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
        }
    }

    private var fileDetailsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("FILE DETAILS")
                .font(.system(size: 10, weight: .black)).tracking(1.4)
                .foregroundStyle(.white.opacity(0.45))
            detail("Extension", ext.isEmpty ? "(none)" : "." + ext)
            detail("Detected format", detection?.displayName ?? "Unavailable")
            detail("Detection", detection?.confidence.rawValue ?? "Unavailable")
            detail("Size", ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file))
            detail("Header", headerHex.isEmpty ? "Unavailable" : headerHex)
            detail("Processing", processingDescription)
        }
        .padding(15)
        .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
    }

        private var capabilityDescription: String {
        switch ext {
        case "dds": return "DirectDraw Surface texture • BC1/BC2/BC3/BC4/BC5 and 32-bit decode preview"
        case "obj", "dae", "scn", "usdz", "stl", "ply": return "Interchange 3D model • SceneKit / Model I/O viewer and OBJ export"
        case "ydr", "ydd", "yft", "ybn", "ycd", "ymap", "ytyp": return "GTA V RAGE resource • format-specific parser not yet installed"
        case "xml", "meta", "ini", "dat", "json", "txt", "cfg", "ymt", "mtl", "lua", "cs", "js": return "Text / metadata / script source • editable with validation and backup"
        case "asi", "dll": return "Script Hook plugin binary • inspect and preserve; cannot execute/recompile on iOS"
        default: return "Imported asset • generic safe inspector"
        }
    }


    private var processingDescription: String {
        if ["obj", "dae", "scn", "usdz", "stl", "ply"].contains(ext) { return "3D model workshop available" }
        if ["xml", "meta", "ini", "cfg", "json", "txt", "dat", "ymt", "mtl", "lua", "cs", "js"].contains(ext) { return "UTF-8 metadata editor available" }
        if ext == "dds" { return image == nil ? "DDS decoder unavailable for this file" : "DDS pixels decoded for preview" }
        return "Read-only inspection fallback"
    }

    private var footerDescription: String {
        if ["obj", "dae", "scn", "usdz", "stl", "ply"].contains(ext) {
            return "This interchange model can be previewed and transformed in the 3D workshop. Export currently writes triangle geometry and positions to OBJ; GTA proprietary model resources are not decoded here."
        }
        if ["xml", "meta", "ini", "cfg", "json", "txt", "dat", "ymt", "mtl", "lua", "cs", "js"].contains(ext) {
            return "This UTF-8 text resource can be edited and saved with backup. Validation checks JSON/XML syntax only; it does not validate GTA-specific schemas or binary resource layouts."
        }
        if ext == "dds" { return "DDS preview decoding does not imply YTD replacement or a DDS encoder. The original file remains available to share/export." }
        return "This file is safely opened inside YTD Studio. No format-specific editor/recompiler is available for this type, so its original bytes are preserved."
    }

    private var checkerboard: some View {
        GeometryReader { proxy in
            let side: CGFloat = 14
            Path { path in
                for y in stride(from: CGFloat.zero, to: proxy.size.height, by: side) {
                    for x in stride(from: CGFloat.zero, to: proxy.size.width, by: side) {
                        if (Int(x / side) + Int(y / side)) % 2 == 0 {
                            path.addRect(CGRect(x: x, y: y, width: side, height: side))
                        }
                    }
                }
            }.fill(.white.opacity(0.09))
        }
    }

    private func detail(_ key: String, _ value: String) -> some View {
        HStack(alignment: .top) {
            Text(key).foregroundStyle(.white.opacity(0.48))
            Spacer(minLength: 12)
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
                .foregroundStyle(.white).font(.system(size: 11, design: .monospaced))
        }.font(.system(size: 11))
    }

    @ViewBuilder private var engineSection: some View {
        if let r = engineReport, !(r.summary.isEmpty && r.details.isEmpty && r.warnings.isEmpty) {
            VStack(alignment: .leading, spacing: 6) {
                Text("ENGINE ANALYSIS")
                    .font(.system(size: 10, weight: .black)).tracking(1.4)
                    .foregroundStyle(.white.opacity(0.45))
                if !r.summary.isEmpty { Text(r.summary).font(.system(size: 13, weight: .bold)) }
                ForEach(Array(r.details.prefix(40).enumerated()), id: \.offset) { item in
                    Text(item.element).font(.system(size: 11, design: .monospaced)).foregroundStyle(.white.opacity(0.75))
                }
                ForEach(Array(r.warnings.enumerated()), id: \.offset) { item in
                    Label(item.element, systemImage: "exclamationmark.triangle").font(.system(size: 11)).foregroundStyle(.orange)
                }
                if !r.dependencies.isEmpty {
                    Text("Depends on: " + r.dependencies.joined(separator: ", ")).font(.system(size: 11)).foregroundStyle(.white.opacity(0.6))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(15)
            .background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    /// Runs the format-specific engine (resource, metadata, audio, plugin, script) off the main thread.
    private func loadEngineReport() async {
        let url = fileURL
        let options = StudioProcessingSettings.options()
        let report: ModFileReport? = await Task.detached(priority: .userInitiated) { () -> ModFileReport? in
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let work = try? StudioFiles.makeWorkDirectory("Inspect") else { return nil }
            defer { try? FileManager.default.removeItem(at: work) }
            var notes: [String] = []
            let staged = UniversalModEngine.StagedFile(path: url.lastPathComponent, url: url)
            let reports = try? UniversalModEngine.analyzeFile(staged, options: options, availableFiles: [], work: work,
                                                              cancel: CancelFlag(), depth: UniversalModEngine.inspectorDepth, notes: &notes)
            return reports?.first
        }.value
        engineReport = report
    }

    private func loadPreview() {
        do {
            let values = try fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true else { throw NSError(domain: "YTDStudio.Inspector", code: 1, userInfo: [NSLocalizedDescriptionKey: "Only regular files can be inspected."]) }
            byteCount = Int64(values.fileSize ?? 0)
            detection = try AssetFormatRegistry.inspect(url: fileURL)
            if CharacterAssetSetDetector.isCharacterResource(ext) {
                let hasScope = fileURL.startAccessingSecurityScopedResource()
                defer { if hasScope { fileURL.stopAccessingSecurityScopedResource() } }
                characterFiles = CharacterAssetSetDetector.detect(for: fileURL)
            }
            let handle = try FileHandle(forReadingFrom: fileURL)
            defer { try? handle.close() }
            let header = try handle.read(upToCount: 64) ?? Data()
            headerHex = header.map { String(format: "%02X", $0) }.joined(separator: " ")

            if ["png", "jpg", "jpeg", "tif", "tiff", "bmp"].contains(ext), byteCount <= 128 * 1024 * 1024 {
                image = UIImage(contentsOfFile: fileURL.path)
            } else if ext == "dds", byteCount <= 256 * 1024 * 1024 {
                let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
                let decoded = try TextureDDSDecoder.decode(data)
                image = decoded.image
                ddsDetails = "\(decoded.width) × \(decoded.height) • \(decoded.format) • \(decoded.mipCount) mip levels"
            } else if ["xml", "meta", "ini", "dat", "json", "txt", "cfg", "ymt", "mtl", "lua", "cs", "js"].contains(ext), byteCount <= 2 * 1024 * 1024 {
                let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
                textPreview = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
