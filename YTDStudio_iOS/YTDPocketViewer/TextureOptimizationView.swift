import SwiftUI
import ImageIO
import UniformTypeIdentifiers
import CoreGraphics

/// Real image-file optimization. This deliberately does not rewrite GTA YTD/RSC7
/// containers: those need a resource-aware texture encoder and pointer-safe serializer.
struct TextureOptimizationView: View {
    let sourceURL: URL

    @Environment(\.dismiss) private var dismiss
    @State private var maxDimension: Double = 2048
    @State private var quality: Double = 0.78
    @State private var outputFormat = "png"
    @State private var stripMetadata = true
    @State private var preserveOriginalDimensions = false
    @State private var outputURL: URL?
    @State private var originalSize: Int64 = 0
    @State private var outputSize: Int64 = 0
    @State private var isWorking = false
    @State private var errorMessage: String?

    private let formats = ["png", "jpeg", "heic"]

    private var sourceExtension: String { sourceURL.pathExtension.lowercased() }
    private var supportsImageIO: Bool { ["png", "jpg", "jpeg", "tif", "tiff", "bmp", "gif", "heic", "heif"].contains(sourceExtension) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Source image") {
                    LabeledContent("File", value: sourceURL.lastPathComponent)
                    LabeledContent("Original size", value: ByteCountFormatter.string(fromByteCount: originalSize, countStyle: .file))
                    LabeledContent("Input", value: sourceExtension.uppercased())
                }
                Section("Optimization controls") {
                    Toggle("Keep original dimensions", isOn: $preserveOriginalDimensions)
                    if !preserveOriginalDimensions {
                        VStack(alignment: .leading) {
                            HStack { Text("Maximum dimension"); Spacer(); Text("\(Int(maxDimension)) px").monospacedDigit() }
                            Slider(value: $maxDimension, in: 256...8192, step: 256)
                        }
                    }
                    Picker("Output format", selection: $outputFormat) {
                        Text("PNG — lossless / transparency").tag("png")
                        Text("JPEG — lossy / smaller").tag("jpeg")
                        Text("HEIC — efficient / lossy").tag("heic")
                    }
                    if outputFormat != "png" {
                        VStack(alignment: .leading) {
                            HStack { Text("Quality"); Spacer(); Text("\(Int(quality * 100))%").monospacedDigit() }
                            Slider(value: $quality, in: 0.35...1.0, step: 0.01)
                        }
                        Text("JPEG/HEIC may discard transparency and introduce visual artifacts. Compare the result in-game before replacing a texture.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                    Toggle("Remove metadata", isOn: $stripMetadata)
                }
                Section {
                    Button {
                        optimize()
                    } label: {
                        HStack {
                            Spacer()
                            if isWorking { ProgressView() } else { Label("Optimize and create copy", systemImage: "wand.and.stars") }
                            Spacer()
                        }
                    }
                    .disabled(isWorking || !supportsImageIO)
                    if !supportsImageIO {
                        Text("This source format is not supported by the built-in ImageIO optimizer.")
                            .font(.caption).foregroundStyle(.orange)
                    }
                }
                if let outputURL {
                    Section("Optimized result") {
                        LabeledContent("Output", value: outputURL.lastPathComponent)
                        LabeledContent("New size", value: ByteCountFormatter.string(fromByteCount: outputSize, countStyle: .file))
                        let saved = max(0, originalSize - outputSize)
                        let percent = originalSize > 0 ? Double(saved) / Double(originalSize) * 100 : 0
                        LabeledContent("Space saved", value: "\(ByteCountFormatter.string(fromByteCount: saved, countStyle: .file)) (\(percent.formatted(.number.precision(.fractionLength(1))))%)")
                        SaveToFilesButton(title: "Save optimized copy to Files", filename: outputURL.lastPathComponent, source: .file(outputURL))
                        ShareLink(item: outputURL) {
                            Label("Export optimized copy", systemImage: "square.and.arrow.up")
                        }
                    }
                }
                Section("Important format boundary") {
                    Text("This tool optimizes standalone raster images. It does not claim to recompile YTD, YDR, YFT, YBN, YMAP, shader caches, audio banks, or ASI/DLL plugins. Those need dedicated GTA-aware readers and writers. The original is never overwritten.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Texture Optimizer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { originalSize = ((try? sourceURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize).map(Int64.init) ?? 0 }
            .alert("Optimization failed", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "Unknown error") }
        }
    }

    private func optimize() {
        guard !isWorking else { return }
        isWorking = true
        outputURL = nil
        let scoped = sourceURL.startAccessingSecurityScopedResource()
        defer { if scoped { sourceURL.stopAccessingSecurityScopedResource() } }

        do {
            guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
                  CGImageSourceGetCount(source) > 0 else {
                throw failure("Image decoder could not read this file.")
            }
            let maxPixels = preserveOriginalDimensions ? 0 : Int(maxDimension)
            var thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true
            ]
            if maxPixels > 0 { thumbnailOptions[kCGImageSourceThumbnailMaxPixelSize] = maxPixels }
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
                throw failure("Could not decode the source image.")
            }

            let type: CFString
            let ext: String
            switch outputFormat {
            case "jpeg": type = UTType.jpeg.identifier as CFString; ext = "jpg"
            case "heic": type = UTType.heic.identifier as CFString; ext = "heic"
            default: type = UTType.png.identifier as CFString; ext = "png"
            }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("YTDStudioOptimized", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destinationURL = directory.appendingPathComponent(sourceURL.deletingPathExtension().lastPathComponent + "_optimized." + ext)
            try? FileManager.default.removeItem(at: destinationURL)
            guard let destination = CGImageDestinationCreateWithURL(destinationURL as CFURL, type, 1, nil) else {
                throw failure("Could not create the optimized output.")
            }
            var properties: [CFString: Any] = stripMetadata
                ? [:]
                : ((CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:])
            if outputFormat != "png" { properties[kCGImageDestinationLossyCompressionQuality] = quality }
            // Metadata is copied only when explicitly requested; otherwise the decoded
            // image is written without source EXIF/GPS metadata.
            CGImageDestinationAddImage(destination, image, properties as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw failure("Image encoder failed to finalize the output.")
            }
            let size = try destinationURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            outputURL = destinationURL
            outputSize = Int64(size)
            isWorking = false
        } catch {
            isWorking = false
            errorMessage = error.localizedDescription
        }
    }

    private func failure(_ message: String) -> NSError {
        NSError(domain: "YTDStudio.TextureOptimizer", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
