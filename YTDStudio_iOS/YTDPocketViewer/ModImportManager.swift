import SwiftUI
import UIKit
import UniformTypeIdentifiers
import CryptoKit

// MARK: - Native document picker

/// Presents the system Files browser (`UIDocumentPickerViewController`) directly from UIKit.
///
/// Why not only `.fileImporter`? SwiftUI drops or ignores `.fileImporter` presentations when more than
/// one is attached to a view hierarchy or when a sheet is animating, and an unregistered custom
/// `UTType` in `allowedContentTypes` (which happens when the app runs under LiveContainer, where the
/// guest app's Info.plist UTI declarations are not registered with the system) can leave the picker
/// with nothing selectable. This presenter uses only built-in system types (`.item`, `.folder`), so
/// every file in every Files location is selectable regardless of UTI registration.
enum ModDocumentPicker {
    private static var activeDelegate: PickerDelegate?

    /// - Parameters:
    ///   - folder: false (default) = pick FILES. The system copies each picked file into this app's
    ///     sandbox BEFORE the delegate is called (`asCopy: true`), so no security-scoped access to the
    ///     provider is needed and nothing depends on a provider URL staying readable.
    ///     true = pick a FOLDER (iOS cannot copy folders, so this one returns a security-scoped URL).
    ///   - multiple: allow selecting several items at once.
    ///   - completion: called on the main thread with the picked URLs (empty on cancel).
    /// Callable from any context; the UIKit work hops to the main actor itself.
    static func present(folder: Bool = false, multiple: Bool, completion: @escaping ([URL]) -> Void) {
        Task { @MainActor in
            guard let presenter = topViewController() else {
                completion([])
                ModImportCoordinator.reportPresentationFailure()
                return
            }
            let picker: UIDocumentPickerViewController
            if folder {
                picker = UIDocumentPickerViewController(forOpeningContentTypes: [.folder], asCopy: false)
            } else {
                picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
            }
            picker.allowsMultipleSelection = multiple
            picker.shouldShowFileExtensions = true
            let delegate = PickerDelegate { urls in
                activeDelegate = nil
                completion(urls)
            }
            activeDelegate = delegate
            picker.delegate = delegate
            presenter.present(picker, animated: true)
        }
    }

    private final class PickerDelegate: NSObject, UIDocumentPickerDelegate {
        let done: ([URL]) -> Void
        init(done: @escaping ([URL]) -> Void) { self.done = done }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) { deliver(urls) }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { deliver([]) }

        /// Hand results back only AFTER the picker's dismissal animation has finished.
        /// The picker is presented through UIKit, so SwiftUI does not know it is still on screen.
        /// State changes made during dismissal (opening a sheet, showing an alert, starting the
        /// import UI) are silently dropped by SwiftUI, which looks exactly like "I pressed Open
        /// and nothing happened". Deferring one dismissal-length tick makes them reliable.
        private func deliver(_ urls: [URL]) {
            let finish = done
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { finish(urls) }
        }
    }

    @MainActor
    fileprivate static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.filter { $0.activationState == .foregroundActive }.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first(where: \.isKeyWindow)
        var top = window?.rootViewController
        while let presented = top?.presentedViewController, !presented.isBeingDismissed { top = presented }
        return top
    }
}

// MARK: - Imported item model

enum ImportItemState: Equatable {
    case pending, copying, hashing, done
    case failed(String)
}

struct ImportedItem: Identifiable {
    let id = UUID()
    /// Path relative to the import root (preserves folder structure for folder imports).
    let relativePath: String
    /// Copy inside the app's working directory. Originals are never touched.
    let workingURL: URL
    var size: Int64
    var sha256: String
    var state: ImportItemState
}

// MARK: - Import coordinator

/// Copies picked files/folders into `Application Support/YTDStudio/Projects/<id>/original/`
/// (the only place originals live; optimization output goes to a sibling `optimized/` folder).
@MainActor
final class ModImportCoordinator: ObservableObject {
    static var presentationFailureHandler: (() -> Void)?
    static func reportPresentationFailure() { presentationFailureHandler?() }

    /// Hard per-file ceiling; larger files are rejected with a clear message rather than silently skipped.
    static let maxFileBytes: Int64 = 2 * 1024 * 1024 * 1024

    @Published var items: [ImportedItem] = []
    @Published var isImporting = false
    @Published var statusLine = ""
    @Published var errors: [String] = []
    @Published private(set) var projectID = UUID()

    var projectRoot: URL { ModProjectStore.root(for: projectID) }
    var originalRoot: URL { projectRoot.appendingPathComponent("original", isDirectory: true) }

    func reset() {
        items = []; errors = []; statusLine = ""; projectID = UUID()
    }

    func pickFiles() { pick(folder: false) }
    func pickFolder() { pick(folder: true) }

    private func pick(folder: Bool) {
        Self.presentationFailureHandler = { [weak self] in
            self?.errors.append("The Files browser could not be presented. Close any open sheet and try again.")
        }
        ModDocumentPicker.present(folder: folder, multiple: !folder) { [weak self] urls in
            guard let self, !urls.isEmpty else { return }
            self.importURLs(urls)
        }
    }

    func importURLs(_ urls: [URL]) {
        guard !isImporting else { return }
        isImporting = true
        errors = []
        let root = originalRoot
        let existing = Set(items.map(\.relativePath))
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = ModImportWorker.run(urls: urls, destination: root, alreadyImported: existing) { line in
                Task { @MainActor in self?.statusLine = line }
            }
            await MainActor.run {
                guard let self else { return }
                self.items.append(contentsOf: outcome.items)
                self.errors.append(contentsOf: outcome.errors)
                self.statusLine = outcome.items.isEmpty && !outcome.errors.isEmpty
                    ? "Nothing was imported."
                    : "Imported \(outcome.items.count) file(s)."
                self.isImporting = false
            }
        }
    }

    func remove(_ item: ImportedItem) {
        try? FileManager.default.removeItem(at: item.workingURL)
        items.removeAll { $0.id == item.id }
    }
}

struct ModImportOutcome: Sendable {
    var items: [ImportedItem]
    var errors: [String]
}

/// Runs off the main thread. Every failure becomes a user-visible message; nothing is dropped silently.
enum ModImportWorker {
    static func run(urls: [URL], destination: URL, alreadyImported: Set<String>,
                    progress: @escaping @Sendable (String) -> Void) -> ModImportOutcome {
        var outcome = ModImportOutcome(items: [], errors: [])
        let fm = FileManager.default
        do { try fm.createDirectory(at: destination, withIntermediateDirectories: true) }
        catch {
            outcome.errors.append("Could not create the working folder: \(error.localizedDescription)")
            return outcome
        }
        var taken = alreadyImported

        for picked in urls {
            // Security scope must stay open for the whole read, including folder enumeration.
            let scoped = picked.startAccessingSecurityScopedResource()
            // Files picked with asCopy:true live in this app's tmp Inbox; once copied into the project
            // that temporary copy is removed so large mods are not stored twice.
            defer {
                if scoped { picked.stopAccessingSecurityScopedResource() }
                if ImportStager.isInsideTemporaryDirectory(picked) { try? fm.removeItem(at: picked) }
            }

            let isDir = (try? picked.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDir {
                let folderName = picked.lastPathComponent
                var found = 0
                var coordError: NSError?
                NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: picked, options: [], error: &coordError) { dirURL in
                    guard let walker = fm.enumerator(at: dirURL, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
                                                     options: [.skipsHiddenFiles]) else {
                        outcome.errors.append("\(folderName): the folder could not be listed.")
                        return
                    }
                    let basePath = dirURL.standardizedFileURL.path
                    for case let file as URL in walker {
                        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                        var rel = file.standardizedFileURL.path
                        if rel.hasPrefix(basePath) { rel = String(rel.dropFirst(basePath.count)) }
                        rel = folderName + (rel.hasPrefix("/") ? rel : "/" + rel)
                        found += 1
                        copyOne(source: file, relativePath: rel, destination: destination, taken: &taken,
                                outcome: &outcome, progress: progress)
                    }
                }
                if let coordError { outcome.errors.append("\(folderName): \(coordError.localizedDescription)") }
                else if found == 0 { outcome.errors.append("\(folderName): the folder contains no importable files.") }
            } else {
                var coordError: NSError?
                NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: picked, options: [], error: &coordError) { fileURL in
                    copyOne(source: fileURL, relativePath: picked.lastPathComponent, destination: destination,
                            taken: &taken, outcome: &outcome, progress: progress)
                }
                if let coordError { outcome.errors.append("\(picked.lastPathComponent): \(coordError.localizedDescription)") }
            }
        }
        return outcome
    }

    private static func copyOne(source: URL, relativePath: String, destination: URL, taken: inout Set<String>,
                                outcome: inout ModImportOutcome, progress: @Sendable (String) -> Void) {
        let fm = FileManager.default
        let name = source.lastPathComponent
        guard isSafeRelative(relativePath) else {
            outcome.errors.append("\(name): unsafe path rejected.")
            return
        }
        do {
            let values = try source.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isUbiquitousItemKey,
                                                              .ubiquitousItemDownloadingStatusKey])
            if values.isUbiquitousItem == true,
               let status = values.ubiquitousItemDownloadingStatus, status != .current {
                // Coordinated read triggers the download; make the wait visible.
                progress("Downloading \(name) from iCloud…")
                try? fm.startDownloadingUbiquitousItem(at: source)
            }
            guard values.isRegularFile == true else { throw ImportFailure("not a regular file.") }
            let size = Int64(values.fileSize ?? 0)
            guard size > 0 else { throw ImportFailure("the file is empty or its size could not be read (it may still be downloading).") }
            guard size <= ModImportCoordinator.maxFileBytes else {
                throw ImportFailure("\(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) exceeds the 2 GB per-file limit.")
            }

            var unique = relativePath
            var counter = 2
            while taken.contains(unique.lowercased()) {
                let ns = relativePath as NSString
                unique = ns.deletingPathExtension + " (\(counter))" + (ns.pathExtension.isEmpty ? "" : "." + ns.pathExtension)
                counter += 1
            }
            taken.insert(unique.lowercased())

            let target = destination.appendingPathComponent(unique)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.removeItem(at: target)
            progress("Copying \(name)…")
            try fm.copyItem(at: source, to: target)

            progress("Hashing \(name)…")
            let digest = try sha256(of: target)
            let copiedSize = ((try? fm.attributesOfItem(atPath: target.path)[.size]) as? NSNumber)?.int64Value ?? -1
            guard copiedSize == size else {
                try? fm.removeItem(at: target)
                throw ImportFailure("copy verification failed (\(copiedSize) of \(size) bytes). Try again.")
            }
            outcome.items.append(ImportedItem(relativePath: unique, workingURL: target, size: size, sha256: digest, state: .done))
        } catch let failure as ImportFailure {
            outcome.errors.append("\(name): \(failure.message)")
        } catch {
            outcome.errors.append("\(name): \(error.localizedDescription)")
        }
    }

    /// Streaming SHA-256 so multi-hundred-MB files never need to fit in memory.
    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk: Data? = try autoreleasepool { try handle.read(upToCount: 1 << 20) }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func isSafeRelative(_ path: String) -> Bool {
        guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0") else { return false }
        return !path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    private struct ImportFailure: Error { let message: String; init(_ m: String) { message = m } }
}


// MARK: - Staging (home screen single-file open)

/// Copies a picked / opened document into app-owned storage so that nothing downstream depends on a
/// picker, provider or share-extension URL still being readable later (sheets, async tasks, retries).
enum ImportStager {
    struct StageError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static let maxBytes: Int64 = 2 * 1024 * 1024 * 1024

    static var inboxRoot: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("YTDStudio/Inbox", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func isInsideTemporaryDirectory(_ url: URL) -> Bool {
        let tmp = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
        return url.resolvingSymlinksInPath().path.hasPrefix(tmp + "/")
    }

    /// Blocking: call off the main thread. Returns the app-owned copy (same file name and extension).
    /// `retain`: the copy is marked in use until the screen calls `StudioStorage.release(importedCopy:)`, so
    /// the Storage Manager can't delete it meanwhile. Screens that never release it pass false.
    static func stage(_ source: URL, retain: Bool = true) throws -> URL {
        let fm = FileManager.default
        guard source.isFileURL else {
            throw StageError(message: "YTD Studio can only import local document URLs. Save the shared item to Files first, then open it again.")
        }
        let name = source.lastPathComponent
        guard !name.isEmpty, name != "/" else { throw StageError(message: "The selected item has no file name.") }

        purgeStale()
        // Already a staged copy (e.g. picked again from the app's own storage): use it as it is.
        if StudioStorage.isStagedCopy(source) { if retain { ActiveWorkRegistry.shared.add(source) }; return source }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        // The same file staged before (same name, size and first/last 64 KB): reuse it, no duplicate entry.
        if let print = StudioStorage.quickFingerprint(source), let existing = StudioStorage.existingStagedCopy(name: name, fingerprint: print) {
            if retain { ActiveWorkRegistry.shared.add(existing) }
            return existing
        }

        var coordError: NSError?
        var stageError: Error?
        var result: URL?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordError) { readable in
            do {
                let values = try readable.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard values.isRegularFile == true else {
                    throw StageError(message: "\(name) is not a regular file. Select a file, not a folder.")
                }
                guard let size = values.fileSize, size > 0 else {
                    throw StageError(message: "\(name) is empty or its size could not be read (it may still be downloading from iCloud).")
                }
                guard Int64(size) <= maxBytes else {
                    throw StageError(message: "\(name) is \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)), which exceeds the 2 GB import limit.")
                }

                // Content-addressed staging: opening the same file repeatedly reuses its verified
                // app-owned copy instead of creating another multi-GB Inbox/<UUID> duplicate.
                let digest = try StudioHash.sha256Hex(of: readable)
                let dir = inboxRoot.appendingPathComponent(digest, isDirectory: true)
                let target = dir.appendingPathComponent(name)
                if fm.fileExists(atPath: target.path) {
                    if StudioFiles.size(target) == Int64(size),
                       (try? StudioHash.sha256Hex(of: target)) == digest {
                        result = target
                        return
                    }
                    try fm.removeItem(at: target)
                }
                // The digest folder may contain another filename with identical bytes; never remove
                // that sibling while staging this name.
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                do {
                    try fm.copyItem(at: readable, to: target)
                    let copied = StudioFiles.size(target)
                    guard copied == Int64(size), (try StudioHash.sha256Hex(of: target)) == digest else {
                        throw StageError(message: "Copy verification failed for \(name). The staged copy was removed; try again.")
                    }
                } catch {
                    try? fm.removeItem(at: dir)
                    throw error
                }
                result = target
            } catch {
                stageError = error
            }
        }
        if let coordError { throw coordError }
        if let stageError { throw stageError }
        guard let staged = result else { throw StageError(message: "The selected file could not be staged.") }
        if isInsideTemporaryDirectory(source) { try? fm.removeItem(at: source) }
        if retain { ActiveWorkRegistry.shared.add(staged) }   // in use until the screen releases it
        return staged
    }

    /// Staged copies older than a day are no longer referenced by any open screen.
    private static func purgeStale() {
        let fm = FileManager.default
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        let dirs = (try? fm.contentsOfDirectory(at: inboxRoot, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for dir in dirs {
            let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? Date()
            if modified < cutoff, !ActiveWorkRegistry.shared.contains(dir) { try? fm.removeItem(at: dir) }
        }
    }
}

// MARK: - Export (Save to Files)

enum ExportSource {
    case file(URL)
    case data(Data)
}

struct ExportFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// Presents the system "Save to Files" sheet (`UIDocumentPickerViewController(forExporting:)`).
/// Success is reported only after iOS confirms where the file was written.
enum ModDocumentExporter {
    private static var activeDelegate: ExportDelegate?

    static func sanitizedFilename(_ name: String) -> String {
        let cleaned = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? "YTDStudio-export" : cleaned
    }

    static func fileSize(_ url: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber)?.int64Value ?? -1
    }

    /// Produces a complete, non-empty file called `filename` (extension preserved) ready to be exported.
    static func stage(source: ExportSource, filename: String) throws -> URL {
        let fm = FileManager.default
        let name = sanitizedFilename(filename)
        switch source {
        case .data(let data):
            guard !data.isEmpty else { throw ExportFailure(message: "There is nothing to export: the optimized data is empty.") }
            let dir = fm.temporaryDirectory.appendingPathComponent("YTDStudio-Export-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(name)
            try data.write(to: url, options: .atomic)
            guard fileSize(url) == Int64(data.count) else {
                throw ExportFailure(message: "The export file was not written completely. Try again.")
            }
            return url
        case .file(let src):
            guard fm.fileExists(atPath: src.path) else {
                throw ExportFailure(message: "The file to export no longer exists. Prepare the export again.")
            }
            let size = fileSize(src)
            guard size > 0 else { throw ExportFailure(message: "The file to export is empty, so nothing was saved.") }
            if src.lastPathComponent == name { return src }
            let dir = fm.temporaryDirectory.appendingPathComponent("YTDStudio-Export-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent(name)
            try fm.copyItem(at: src, to: url)
            guard fileSize(url) == size else { throw ExportFailure(message: "The export copy was incomplete. Try again.") }
            return url
        }
    }

    /// completion(.success(url)) = saved at `url`; .success(nil) = user cancelled; .failure = real error.
    static func present(fileURL: URL, completion: @escaping (Result<URL?, Error>) -> Void) {
        Task { @MainActor in
            guard fileSize(fileURL) > 0 else {
                completion(.failure(ExportFailure(message: "The export file is missing or empty, so nothing was saved.")))
                return
            }
            guard let presenter = ModDocumentPicker.topViewController() else {
                completion(.failure(ExportFailure(message: "The Save to Files sheet could not be presented. Close any open sheet and try again.")))
                return
            }
            let picker = UIDocumentPickerViewController(forExporting: [fileURL], asCopy: true)
            let delegate = ExportDelegate { result in
                activeDelegate = nil
                completion(result)
            }
            activeDelegate = delegate
            picker.delegate = delegate
            presenter.present(picker, animated: true)
        }
    }

    private final class ExportDelegate: NSObject, UIDocumentPickerDelegate {
        let done: (Result<URL?, Error>) -> Void
        init(done: @escaping (Result<URL?, Error>) -> Void) { self.done = done }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let saved = urls.first else {
                deliver(.failure(ExportFailure(message: "The Files app did not report where the file was saved.")))
                return
            }
            let scoped = saved.startAccessingSecurityScopedResource()
            defer { if scoped { saved.stopAccessingSecurityScopedResource() } }
            if ModDocumentExporter.fileSize(saved) == 0 {
                deliver(.failure(ExportFailure(message: "The file was saved but is empty. Try saving again.")))
            } else {
                deliver(.success(saved))
            }
        }

        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { deliver(.success(nil)) }

        /// Same reasoning as the open picker: report only after the sheet has finished dismissing.
        private func deliver(_ result: Result<URL?, Error>) {
            let finish = done
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { finish(result) }
        }
    }
}

/// Reusable "Save to Files…" button with an honest status line. The export is handed to the system sheet as it
/// is (or as a hard link when its name must change): it is never copied into memory, staging runs off the main
/// thread, and "Saved" appears only after the destination was checked to have exactly the export's size. The
/// app's copy is removed (by policy) only after that check. Every step is journalled for diagnostics.
struct SaveToFilesButton: View {
    let title: String
    let filename: String
    let source: ExportSource
    /// Called after a verified save; returns true when the app's own copy was then removed (storage policy).
    var onSaved: ((URL) -> Bool)? = nil
    @State private var status: String?
    @State private var failure: String?
    @State private var working = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { run() } label: {
                HStack {
                    if working { ProgressView() }
                    Label(working ? "Preparing…" : title, systemImage: "folder.badge.plus").lineLimit(2)
                }.frame(maxWidth: .infinity).padding(.vertical, 14)
            }.buttonStyle(.borderedProminent).disabled(working)
            if let status {
                Label(status, systemImage: "checkmark.circle.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(.green)
            }
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle.fill").font(.system(size: 12, weight: .semibold)).foregroundStyle(.red)
            }
        }
    }

    private func run() {
        status = nil; failure = nil; working = true
        let source = source, filename = filename, onSaved = onSaved
        Task.detached(priority: .userInitiated) {
            do {
                let original: URL
                var standIn: URL?
                let toPresent: URL
                switch source {
                case .data:
                    toPresent = try ModDocumentExporter.stage(source: source, filename: filename); standIn = toPresent; original = toPresent
                case .file(let src):
                    let staged = try ExportPipeline.stageForPicker(src, filename: filename)
                    toPresent = staged.url; original = src
                    if staged.temporary { standIn = staged.url }
                }
                ActiveWorkRegistry.shared.add(original)
                StudioDiagnostics.shared.record(.exportBegin, detail: toPresent.lastPathComponent, bytes: StudioFiles.size(toPresent))
                await MainActor.run {
                    working = false
                    ModDocumentExporter.present(fileURL: toPresent) { result in
                        Task.detached(priority: .userInitiated) {
                            var ok: String?, bad: String?, verified = false
                            switch result {
                            case .success(let saved?):
                                switch ExportPipeline.verify(saved: saved, expected: toPresent) {
                                case .verified(let n):
                                    verified = true
                                    StudioDiagnostics.shared.record(.exportVerified, detail: saved.lastPathComponent, bytes: n)
                                    ok = "Saved \(saved.lastPathComponent) (\(ByteCountFormatter.string(fromByteCount: n, countStyle: .file)), size checked)"
                                case .sizeMismatch(let e, let f):
                                    StudioDiagnostics.shared.record(.exportFailed, detail: "size \(f) of \(e)", bytes: f)
                                    bad = "The saved file has \(f) of \(e) bytes. The export is kept in the app (Storage Manager); save it again."
                                case .unreadable:
                                    // Some providers (e.g. cloud folders still uploading) can't be read back yet.
                                    StudioDiagnostics.shared.record(.exportWritten, detail: "not readable back: " + saved.lastPathComponent)
                                    ok = "Saved \(saved.lastPathComponent). Its size couldn't be read back from that location, so the app's copy is kept."
                                }
                            case .success(nil):
                                StudioDiagnostics.shared.record(.exportCancelled, detail: toPresent.lastPathComponent)
                            case .failure(let e):
                                StudioDiagnostics.shared.record(.exportFailed, detail: e.localizedDescription)
                                bad = e.localizedDescription + " The export is kept in the app (Storage Manager)."
                            }
                            if let standIn { ExportPipeline.discardStandIn(standIn) }
                            ActiveWorkRegistry.shared.remove(original)
                            let isVerified = verified, okText = ok, problem = bad
                            await MainActor.run {
                                // Storage policy runs on the main actor (callers may touch their models).
                                let removed = isVerified && (onSaved?(original) ?? false)
                                failure = problem
                                status = okText.map { removed ? $0 + " — the app's copy was deleted (storage policy: temporary processing)" : $0 }
                            }
                        }
                    }
                }
            } catch {
                StudioDiagnostics.shared.record(.exportFailed, detail: error.localizedDescription)
                await MainActor.run { working = false; failure = error.localizedDescription }
            }
        }
    }
}
