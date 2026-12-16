import SwiftUI
import UIKit

/// Universal byte-level viewer/patcher for any mod file (ASI, DLL, RSC7 resources, scripts, configs, unknown formats).
/// Reads one window at a time, so large files do not need to fit in memory. Edits are overwrite-only patches held in
/// memory; saving writes a NEW `_patched` copy and never modifies the original file.
struct BinaryHexEditorView: View {
    let fileURL: URL

    @Environment(\.dismiss) private var dismiss
    @State private var fileSize: UInt64 = 0
    @State private var pageOffset: UInt64 = 0
    @State private var pageData = Data()
    @State private var patches: [UInt64: UInt8] = [:]
    @State private var undoStack: [[UInt64: UInt8?]] = []
    @State private var selectedOffset: UInt64 = 0
    @State private var gotoText = ""
    @State private var writeText = ""
    @State private var writeAsASCII = false
    @State private var searchText = ""
    @State private var searchAsASCII = false
    @State private var statusMessage = ""
    @State private var errorMessage: String?
    @State private var patchedURL: URL?
    @State private var isSearching = false

    private let pageSize: UInt64 = 256
    private let bytesPerRow = 16
    private let searchLimit: UInt64 = 512 * 1024 * 1024
    private let maxWriteBytes = 4096

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    navigationControls
                    hexGrid
                    editControls
                    searchControls
                    saveControls
                    Text("Overwrite-only patching: bytes can be changed but the file length cannot. The original file is never modified; a new _patched copy is written. Editing the bytes of a signed, compressed, or checksummed GTA resource can make it unreadable by the game, so keep backups and test on copies.")
                        .font(.system(size: 11)).foregroundStyle(.orange.opacity(0.9))
                }
                .padding(16)
            }
            .navigationTitle("Hex Editor")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { Button("Done") { dismiss() } } }
            .task { openFile() }
            .alert("Hex editor", isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: { Text(errorMessage ?? "") }
        }
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(fileURL.lastPathComponent).font(.system(size: 16, weight: .bold)).textSelection(.enabled)
            Text("\(ByteCountFormatter.string(fromByteCount: Int64(fileSize), countStyle: .file)) • \(fileSize) bytes • \(patches.count) pending byte change(s)")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            if !statusMessage.isEmpty {
                Text(statusMessage).font(.system(size: 11, weight: .semibold)).foregroundStyle(.cyan)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 14))
    }

    private var navigationControls: some View {
        VStack(spacing: 8) {
            HStack {
                Button { movePage(by: -1) } label: { Image(systemName: "chevron.left") }
                    .disabled(pageOffset == 0)
                Spacer()
                Text(String(format: "0x%08llX", pageOffset)).font(.system(size: 13, weight: .bold, design: .monospaced))
                Spacer()
                Button { movePage(by: 1) } label: { Image(systemName: "chevron.right") }
                    .disabled(pageOffset + pageSize >= fileSize)
            }
            HStack {
                TextField("Go to offset (hex, e.g. 1A40, or decimal with #)", text: $gotoText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.system(size: 12, design: .monospaced)).textFieldStyle(.roundedBorder)
                Button("Go") { goToOffset() }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var hexGrid: some View {
        let rows = stride(from: 0, to: pageData.count, by: bytesPerRow).map { $0 }
        return ScrollView(.horizontal) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(rows, id: \.self) { rowStart in
                    hexRow(rowStart)
                }
            }
            .padding(10)
        }
        .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private func hexRow(_ rowStart: Int) -> some View {
        let rowOffset = pageOffset + UInt64(rowStart)
        let end = min(rowStart + bytesPerRow, pageData.count)
        return HStack(spacing: 8) {
            Text(String(format: "%08llX", rowOffset))
                .foregroundStyle(.white.opacity(0.45))
            HStack(spacing: 4) {
                ForEach(rowStart..<end, id: \.self) { index in
                    let absolute = pageOffset + UInt64(index)
                    let value = effectiveByte(at: absolute, original: pageData[pageData.startIndex + index])
                    let changed = patches[absolute] != nil
                    Text(String(format: "%02X", value))
                        .foregroundStyle(changed ? Color.orange : (absolute == selectedOffset ? Color.black : Color.white))
                        .padding(.horizontal, 2)
                        .background(absolute == selectedOffset ? Color.cyan : Color.clear, in: RoundedRectangle(cornerRadius: 3))
                        .onTapGesture { selectedOffset = absolute }
                }
            }
            Text(asciiString(rowStart: rowStart, end: end))
                .foregroundStyle(.white.opacity(0.6))
        }
        .font(.system(size: 11, design: .monospaced))
    }

    private var editControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("WRITE AT SELECTED OFFSET  \(String(format: "0x%llX", selectedOffset))")
                .font(.system(size: 10, weight: .black)).tracking(1.2).foregroundStyle(.white.opacity(0.5))
            Picker("Input", selection: $writeAsASCII) {
                Text("Hex bytes").tag(false)
                Text("ASCII text").tag(true)
            }.pickerStyle(.segmented)
            TextField(writeAsASCII ? "Text to write" : "Bytes, e.g. 90 90 EB 10", text: $writeText)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.system(size: 12, design: .monospaced)).textFieldStyle(.roundedBorder)
            HStack {
                Button("Apply patch") { applyWrite() }.buttonStyle(.borderedProminent)
                Button("Undo") { undoLast() }.buttonStyle(.bordered).disabled(undoStack.isEmpty)
                Button("Discard all", role: .destructive) { discardAll() }.buttonStyle(.bordered).disabled(patches.isEmpty)
            }
        }
        .padding(14).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
    }

    private var searchControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SEARCH FORWARD FROM SELECTED OFFSET")
                .font(.system(size: 10, weight: .black)).tracking(1.2).foregroundStyle(.white.opacity(0.5))
            Picker("Search type", selection: $searchAsASCII) {
                Text("Hex pattern").tag(false)
                Text("ASCII text").tag(true)
            }.pickerStyle(.segmented)
            HStack {
                TextField(searchAsASCII ? "Text to find" : "Pattern, e.g. 4D 5A 90", text: $searchText)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .font(.system(size: 12, design: .monospaced)).textFieldStyle(.roundedBorder)
                Button(isSearching ? "…" : "Find") { runSearch() }
                    .buttonStyle(.borderedProminent).disabled(isSearching)
            }
            Text("Scans the original file bytes (pending patches are not searched), up to 512 MiB past the start offset.")
                .font(.system(size: 10)).foregroundStyle(.secondary)
        }
        .padding(14).background(.white.opacity(0.045), in: RoundedRectangle(cornerRadius: 14))
    }

    private var saveControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            Button { savePatchedCopy() } label: {
                Label("Save patched copy", systemImage: "square.and.arrow.down")
                    .font(.system(size: 13, weight: .bold)).frame(maxWidth: .infinity).padding(13)
                    .background(patches.isEmpty ? Color.gray.opacity(0.4) : Color.cyan, in: RoundedRectangle(cornerRadius: 12))
                    .foregroundStyle(.black)
            }
            .disabled(patches.isEmpty)
            if let patchedURL {
                ShareLink(item: patchedURL) {
                    Label("Export \(patchedURL.lastPathComponent)", systemImage: "square.and.arrow.up")
                        .font(.system(size: 13, weight: .bold)).frame(maxWidth: .infinity).padding(13)
                        .background(.white.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    // MARK: Logic

    private func effectiveByte(at offset: UInt64, original: UInt8) -> UInt8 {
        patches[offset] ?? original
    }

    private func asciiString(rowStart: Int, end: Int) -> String {
        var result = ""
        for index in rowStart..<end {
            let absolute = pageOffset + UInt64(index)
            let value = effectiveByte(at: absolute, original: pageData[pageData.startIndex + index])
            result.append((value >= 0x20 && value < 0x7F) ? Character(UnicodeScalar(value)) : ".")
        }
        return result
    }

    private func openFile() {
        do {
            let values = try fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true else {
                throw NSError(domain: "YTDStudio.HexEditor", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "Only regular files can be opened in the hex editor."])
            }
            fileSize = UInt64(values.fileSize ?? 0)
            guard fileSize > 0 else {
                throw NSError(domain: "YTDStudio.HexEditor", code: 2,
                              userInfo: [NSLocalizedDescriptionKey: "The file is empty."])
            }
            try loadPage(at: 0)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadPage(at offset: UInt64) throws {
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        let aligned = (offset / UInt64(bytesPerRow)) * UInt64(bytesPerRow)
        try handle.seek(toOffset: aligned)
        pageData = try handle.read(upToCount: Int(pageSize)) ?? Data()
        pageOffset = aligned
        if selectedOffset < pageOffset || selectedOffset >= pageOffset + UInt64(pageData.count) {
            selectedOffset = pageOffset
        }
    }

    private func movePage(by direction: Int) {
        let target: UInt64
        if direction < 0 { target = pageOffset >= pageSize ? pageOffset - pageSize : 0 }
        else { target = min(pageOffset + pageSize, fileSize > 0 ? fileSize - 1 : 0) }
        do { try loadPage(at: target) } catch { errorMessage = error.localizedDescription }
    }

    private func goToOffset() {
        let trimmed = gotoText.trimmingCharacters(in: .whitespaces)
        var value: UInt64?
        if trimmed.hasPrefix("#") { value = UInt64(trimmed.dropFirst()) }
        else { value = UInt64(trimmed.replacingOccurrences(of: "0x", with: "", options: .caseInsensitive), radix: 16) }
        guard let offset = value, offset < fileSize else {
            errorMessage = "Enter an offset inside the file (0 to \(fileSize - 1)). Plain numbers are hex; prefix with # for decimal."
            return
        }
        selectedOffset = offset
        do { try loadPage(at: offset) } catch { errorMessage = error.localizedDescription }
    }

    private func parseHexBytes(_ text: String) -> [UInt8]? {
        let cleaned = text.replacingOccurrences(of: "0x", with: "", options: .caseInsensitive)
            .components(separatedBy: CharacterSet(charactersIn: " ,\n\t")).filter { !$0.isEmpty }.joined()
        guard !cleaned.isEmpty, cleaned.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var index = cleaned.startIndex
        while index < cleaned.endIndex {
            let next = cleaned.index(index, offsetBy: 2)
            guard let byte = UInt8(cleaned[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    private func bytesFromInput(_ text: String, ascii: Bool) -> [UInt8]? {
        if ascii { return text.isEmpty ? nil : Array(text.utf8) }
        return parseHexBytes(text)
    }

    private func applyWrite() {
        guard let bytes = bytesFromInput(writeText, ascii: writeAsASCII) else {
            errorMessage = writeAsASCII ? "Enter some text to write." : "Enter an even number of hex digits, for example 90 90 EB 10."
            return
        }
        guard bytes.count <= maxWriteBytes else { errorMessage = "A single patch is limited to \(maxWriteBytes) bytes."; return }
        guard selectedOffset + UInt64(bytes.count) <= fileSize else {
            errorMessage = "That write would run past the end of the file. The file length cannot be changed."
            return
        }
        var previous: [UInt64: UInt8?] = [:]
        for (i, byte) in bytes.enumerated() {
            let offset = selectedOffset + UInt64(i)
            previous[offset] = patches[offset]
            patches[offset] = byte
        }
        undoStack.append(previous)
        statusMessage = "Patched \(bytes.count) byte(s) at \(String(format: "0x%llX", selectedOffset)). Not saved yet."
        patchedURL = nil
    }

    private func undoLast() {
        guard let previous = undoStack.popLast() else { return }
        for (offset, old) in previous { patches[offset] = old }
        statusMessage = "Last patch undone."
        patchedURL = nil
    }

    private func discardAll() {
        patches.removeAll(); undoStack.removeAll(); patchedURL = nil
        statusMessage = "All pending changes discarded."
    }

    private func runSearch() {
        guard let pattern = bytesFromInput(searchText, ascii: searchAsASCII), !pattern.isEmpty, pattern.count <= 256 else {
            errorMessage = "Enter a valid hex pattern or text (1–256 bytes)."
            return
        }
        isSearching = true
        let url = fileURL
        let start = selectedOffset + 1
        let size = fileSize
        let limit = searchLimit
        Task.detached(priority: .userInitiated) {
            let found = BinaryHexEditorView.findPattern(pattern, in: url, from: start, fileSize: size, limit: limit)
            await MainActor.run {
                isSearching = false
                if let found {
                    selectedOffset = found
                    statusMessage = "Found at \(String(format: "0x%llX", found))."
                    do { try loadPage(at: found) } catch { errorMessage = error.localizedDescription }
                } else {
                    statusMessage = "Pattern not found after the selected offset."
                }
            }
        }
    }

    nonisolated static func findPattern(_ pattern: [UInt8], in url: URL, from start: UInt64, fileSize: UInt64, limit: UInt64) -> UInt64? {
        guard start < fileSize, !pattern.isEmpty else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        let chunk = 1024 * 1024
        let overlap = pattern.count - 1
        var position = start
        let end = min(fileSize, start + limit)
        while position < end {
            do { try handle.seek(toOffset: position) } catch { return nil }
            guard let data = try? handle.read(upToCount: chunk + overlap), !data.isEmpty else { return nil }
            let bytes = [UInt8](data)
            if bytes.count >= pattern.count {
                var i = 0
                let last = bytes.count - pattern.count
                while i <= last {
                    if bytes[i] == pattern[0] {
                        var match = true
                        var j = 1
                        while j < pattern.count { if bytes[i + j] != pattern[j] { match = false; break }; j += 1 }
                        if match { return position + UInt64(i) }
                    }
                    i += 1
                }
            }
            if bytes.count <= overlap { return nil }
            position += UInt64(chunk)
        }
        return nil
    }

    private func savePatchedCopy() {
        guard !patches.isEmpty else { return }
        do {
            let scoped = fileURL.startAccessingSecurityScopedResource()
            defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent("hexpatch-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let base = fileURL.deletingPathExtension().lastPathComponent
            let ext = fileURL.pathExtension
            let name = ext.isEmpty ? "\(base)_patched" : "\(base)_patched.\(ext)"
            let destination = directory.appendingPathComponent(name)
            try FileManager.default.copyItem(at: fileURL, to: destination)

            let handle = try FileHandle(forUpdating: destination)
            defer { try? handle.close() }
            for offset in patches.keys.sorted() {
                guard let byte = patches[offset] else { continue }
                try handle.seek(toOffset: offset)
                try handle.write(contentsOf: Data([byte]))
            }
            try handle.synchronize()

            let attributes = try FileManager.default.attributesOfItem(atPath: destination.path)
            let newSize = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            guard newSize == fileSize else {
                throw NSError(domain: "YTDStudio.HexEditor", code: 3,
                              userInfo: [NSLocalizedDescriptionKey: "Patched copy size changed unexpectedly; it was not offered for export."])
            }
            patchedURL = destination
            statusMessage = "Saved \(name) with \(patches.count) changed byte(s). The original was not modified."
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
