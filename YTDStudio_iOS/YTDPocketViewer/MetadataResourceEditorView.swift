import SwiftUI
import Foundation

/// A real text-backed metadata editor. Writes only text resources after format-specific validation.
struct MetadataResourceEditorView: View {
    let fileURL: URL
    @Environment(\.dismiss) private var dismiss
    @State private var contents = ""
    @State private var original = ""
    @State private var status: String?
    @State private var error: String?
    @State private var savedCopyURL: URL?

    private var ext: String { fileURL.pathExtension.lowercased() }
    private var canEdit: Bool { ["xml", "meta", "ini", "cfg", "json", "txt", "dat", "ymt", "mtl", "lua", "cs", "js", "handling", "vehicles"].contains(ext) }
    private var dirty: Bool { contents != original }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Label(dirty ? "UNSAVED CHANGES" : "SOURCE LOADED", systemImage: dirty ? "circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 10, weight: .bold)).foregroundStyle(dirty ? .orange : .green)
                    Spacer()
                    Text("\(contents.utf8.count.formatted()) bytes").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                }.padding(12)
                TextEditor(text: $contents).font(.system(size: 12, design: .monospaced)).scrollContentBackground(.hidden)
                    .padding(8).disabled(!canEdit)
                HStack {
                    Button("Validate") { validate() }.buttonStyle(.bordered)
                    Spacer()
                    Button("Save Copy") { saveCopy() }.buttonStyle(.borderedProminent).disabled(!dirty || !canEdit)
                    Button("Save") { saveInPlace() }.buttonStyle(.borderedProminent).disabled(!dirty || !canEdit)
                }.padding(12)
                if let savedCopyURL {
                    ShareLink(item: savedCopyURL) { Label("Share saved copy", systemImage: "square.and.arrow.up") }
                        .font(.system(size: 11, weight: .bold)).padding(.bottom, 8)
                }
                if let status { Text(status).font(.system(size: 11)).foregroundStyle(.green).padding(.bottom, 8) }
                if !canEdit { Text("This extension is shown for inspection only; in-place editing is disabled.").font(.footnote).foregroundStyle(.orange).padding(8) }
            }
            .background(Color(uiColor: .secondarySystemBackground))
            .navigationTitle(fileURL.lastPathComponent).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } } }
            .task { load() }
            .alert("Metadata error", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) { Button("OK", role: .cancel) {} } message: { Text(error ?? "Unknown error") }
        }
    }
    private func load() {
        do {
            let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
            guard data.count <= 8 * 1024 * 1024, let text = String(data: data, encoding: .utf8) else { throw NSError(domain: "YTDMetadata", code: 1, userInfo: [NSLocalizedDescriptionKey: "File is not valid UTF-8 text or exceeds the 8 MiB editor limit."]) }
            contents = text; original = text
        } catch { self.error = error.localizedDescription }
    }
    private func validate() {
        do {
            switch ext {
            case "json": _ = try JSONSerialization.jsonObject(with: Data(contents.utf8), options: [.fragmentsAllowed])
            case "xml", "meta", "ymt":
                let parser = XMLParser(data: Data(contents.utf8)); let delegate = XMLValidationDelegate(); parser.delegate = delegate
                guard parser.parse(), delegate.valid else { throw NSError(domain: "YTDMetadata", code: 2, userInfo: [NSLocalizedDescriptionKey: delegate.message ?? "XML validation failed."]) }
            default: break
            }
            status = "Validation passed for the available text syntax checks. Game-specific schema validation is not implied."
        } catch { self.error = error.localizedDescription }
    }
    private func saveInPlace() {
        do {
            try validateBeforeWrite()
            let backup = fileURL.deletingLastPathComponent().appendingPathComponent(fileURL.lastPathComponent + ".ytdstudio.bak")
            if !FileManager.default.fileExists(atPath: backup.path) { try FileManager.default.copyItem(at: fileURL, to: backup) }
            try Data(contents.utf8).write(to: fileURL, options: .atomic)
            original = contents; status = "Saved atomically. Original backup: \(backup.lastPathComponent)"
        } catch { self.error = error.localizedDescription }
    }
    private func saveCopy() {
        do {
            try validateBeforeWrite()
            let target = fileURL.deletingLastPathComponent().appendingPathComponent(fileURL.deletingPathExtension().lastPathComponent + ".edited." + ext)
            try Data(contents.utf8).write(to: target, options: .atomic); savedCopyURL = target; status = "Saved copy: \(target.lastPathComponent)"
        } catch { self.error = error.localizedDescription }
    }
    private func validateBeforeWrite() throws {
        guard canEdit else { throw NSError(domain: "YTDMetadata", code: 3, userInfo: [NSLocalizedDescriptionKey: "This resource type is not enabled for editing."]) }
        if ext == "json" { _ = try JSONSerialization.jsonObject(with: Data(contents.utf8), options: [.fragmentsAllowed]) }
        if ["xml", "meta", "ymt"].contains(ext) {
            let parser = XMLParser(data: Data(contents.utf8)); let delegate = XMLValidationDelegate(); parser.delegate = delegate
            guard parser.parse(), delegate.valid else { throw NSError(domain: "YTDMetadata", code: 4, userInfo: [NSLocalizedDescriptionKey: delegate.message ?? "Invalid XML."]) }
        }
    }
}

private final class XMLValidationDelegate: NSObject, XMLParserDelegate {
    var valid = true; var message: String?
    func parser(_ parser: XMLParser, parseErrorOccurred parseError: Error) { valid = false; message = parseError.localizedDescription }
    func parser(_ parser: XMLParser, validationErrorOccurred validationError: Error) { valid = false; message = validationError.localizedDescription }
}
