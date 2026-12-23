// Duplicate File Finder — native macOS app.
// Finds exact duplicate files in a selected folder by content (SHA-256).
// Runs fully locally: no network code, nothing is uploaded.
// Build with ./build-mac-app.sh (compiles, bundles, ad-hoc signs).

import SwiftUI
import AppKit
import CryptoKit
import UniformTypeIdentifiers

// MARK: - Models

struct FoundFile: Identifiable, Hashable {
    var id: String { url.path }
    let url: URL
    let size: Int64
    let modified: Date
    var isSource = false   // true for files in the selected folder (across-Mac mode)
}

struct DuplicateGroup: Identifiable {
    var id: String { hash }
    let hash: String
    let size: Int64
    var files: [FoundFile]
    var sourceFiles: [FoundFile] { files.filter { $0.isSource } }
    var outsideFiles: [FoundFile] { files.filter { !$0.isSource } }
    var wasted: Int64 {
        // Across-Mac mode: every outside copy is reclaimable (source is kept).
        // Within-folder mode: all but one copy.
        sourceFiles.isEmpty
            ? size * Int64(max(files.count - 1, 0))
            : size * Int64(outsideFiles.count)
    }
}

struct ScanOptions {
    var ignoreHidden = true
    var ignoreEmpty = true
    var minSize: Int64 = 0
    var includeLibrary = false   // ~/Library + app data (across-Mac search)
}

struct ScanResult {
    var groups: [DuplicateGroup]
    var scanned: Int        // source/within-folder file count
    var searched: Int = 0   // files examined across the Mac (across mode)
    var unreadable: Int
}

enum ScanMode: String, CaseIterable, Identifiable {
    case within = "Duplicates in folder"
    case across = "Copies across my Mac"
    var id: String { rawValue }
}

enum SearchScope: String, CaseIterable, Identifiable {
    case wholeMac = "Whole Mac"
    case home = "Home folder"
    case custom = "Choose folder…"
    var id: String { rawValue }
}

enum KeepRule: String, CaseIterable, Identifiable {
    case oldest = "Oldest copy"
    case shortest = "Shortest path"
    case alpha = "First A–Z"
    var id: String { rawValue }
}

func keepFile(in group: DuplicateGroup, rule: KeepRule) -> FoundFile {
    switch rule {
    case .oldest:
        return group.files.min {
            $0.modified != $1.modified ? $0.modified < $1.modified : $0.url.path < $1.url.path
        }!
    case .shortest:
        return group.files.min {
            $0.url.path.count != $1.url.path.count
                ? $0.url.path.count < $1.url.path.count : $0.url.path < $1.url.path
        }!
    case .alpha:
        return group.files.min { $0.url.path < $1.url.path }!
    }
}

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

// MARK: - Scanner (staged: size -> sample hash -> full SHA-256)

enum ScanError: Error { case cancelled }

enum Scanner {
    // Directory names never descended into during an across-Mac search:
    // sealed system areas (read-only, duplicates there can't be removed)
    // and dependency trees that would drown the results.
    private static let prunedNames: Set<String> = ["node_modules", ".Trash"]
    private static let prunedPaths: Set<String> = [
        "/System", "/private", "/usr", "/bin", "/sbin", "/etc", "/var",
        "/Library/Caches", "/Library/Logs",
    ]
    private static let packageExtensions: Set<String> = [
        "app", "bundle", "framework", "photoslibrary", "musiclibrary",
        "tvlibrary", "imovielibrary", "key", "pages", "numbers",
    ]

    struct CollectConfig {
        var ignoreHidden = true
        var ignoreEmpty = true
        var minSize: Int64 = 0
        var sizeFilter: Set<Int64>? = nil      // only keep files of these sizes
        var excludePaths: Set<String> = []     // canonical paths to skip (source files)
        var pruneLibrary = false               // skip ~/Library
        var pruneNoise = false                 // skip node_modules etc. (search side)
        var markSource = false
    }

    struct Collected {
        var files: [FoundFile] = []
        var examined = 0
        var unreadable = 0
    }

    static func canonical(_ url: URL) -> String {
        url.resolvingSymlinksInPath().path
    }

    /// Recursive file collection with pruning. Symlinks are not followed and
    /// package bundles (apps, Photos library, …) are not descended into.
    static func collect(roots: [URL], config: CollectConfig,
                        progress: @escaping (String, Double?) -> Void,
                        isCancelled: @escaping () -> Bool) throws -> Collected {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey,
                                      .fileSizeKey, .contentModificationDateKey]
        let homeLibrary = canonical(fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library"))
        var result = Collected()
        let debug = ProcessInfo.processInfo.environment["DFF_DEBUG"] == "1"
        if debug {
            FileHandle.standardError.write(Data(
                "collect roots=\(roots.map { $0.path }) sizeFilter=\(String(describing: config.sizeFilter)) exclude=\(config.excludePaths.count) pruneLib=\(config.pruneLibrary) pruneNoise=\(config.pruneNoise)\n".utf8))
        }
        var stack: [URL] = roots.reversed()
        var seenDirs = Set<String>()
        while let dir = stack.popLast() {
            if isCancelled() { throw ScanError.cancelled }
            let dirPath = canonical(dir)
            if seenDirs.contains(dirPath) { continue }
            seenDirs.insert(dirPath)
            let children: [URL]
            do {
                children = try fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys,
                                                      options: [])
            } catch {
                if debug {
                    FileHandle.standardError.write(Data("collect unreadable dir \(dir.path): \(error)\n".utf8))
                }
                result.unreadable += 1
                continue
            }
            if debug {
                FileHandle.standardError.write(Data("collect dir \(dir.path) children=\(children.count)\n".utf8))
            }
            for url in children {
                if isCancelled() { throw ScanError.cancelled }
                let name = url.lastPathComponent
                if config.ignoreHidden && name.hasPrefix(".") { continue }
                guard let values = try? url.resourceValues(forKeys: Set(keys)),
                      values.isSymbolicLink != true else { continue }
                if values.isDirectory == true {
                    if packageExtensions.contains(url.pathExtension.lowercased()) { continue }
                    let path = canonical(url)
                    if prunedPaths.contains(path) { continue }
                    if config.pruneLibrary && path == homeLibrary { continue }
                    if config.pruneNoise && prunedNames.contains(name) { continue }
                    stack.append(url)
                } else if values.isRegularFile == true, let size = values.fileSize {
                    result.examined += 1
                    let size64 = Int64(size)
                    if config.ignoreEmpty && size64 == 0 { continue }
                    if size64 < config.minSize { continue }
                    if let filter = config.sizeFilter, !filter.contains(size64) { continue }
                    if config.excludePaths.contains(canonical(url)) { continue }
                    result.files.append(FoundFile(
                        url: url, size: size64,
                        modified: values.contentModificationDate ?? .distantPast,
                        isSource: config.markSource))
                    if result.examined % 5000 == 0 {
                        progress("Scanning… \(result.examined) files checked, \(result.files.count) possible matches",
                                 nil)
                    }
                }
            }
        }
        return result
    }

    /// Roots for "whole Mac": your home folder, /Applications, /Users/Shared
    /// and every mounted external volume. Sealed system folders are excluded
    /// by the collector's pruning (see prunedPaths).
    static func wholeMacRoots() -> [URL] {
        let fm = FileManager.default
        var roots = [fm.homeDirectoryForCurrentUser,
                     URL(fileURLWithPath: "/Applications"),
                     URL(fileURLWithPath: "/Users/Shared")]
        if let volumes = try? fm.contentsOfDirectory(
            at: URL(fileURLWithPath: "/Volumes"), includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []) {
            for volume in volumes {
                let isLink = (try? volume.resourceValues(forKeys: [.isSymbolicLinkKey]))?
                    .isSymbolicLink ?? false
                // The boot volume appears here as a symlink to / — skip it,
                // its contents are already covered by the roots above.
                if !isLink { roots.append(volume) }
            }
        }
        let existing = roots.filter { fm.fileExists(atPath: $0.path) }
        if ProcessInfo.processInfo.environment["DFF_DEBUG"] == "1" {
            FileHandle.standardError.write(Data("wholeMacRoots all=\(roots.map { $0.path }) existing=\(existing.map { $0.path })\n".utf8))
        }
        return existing
    }

    /// Duplicates within one folder (original mode).
    static func scan(root: URL, options: ScanOptions,
                     progress: @escaping (String, Double?) -> Void,
                     isCancelled: @escaping () -> Bool) throws -> ScanResult {
        let collected = try collect(
            roots: [root],
            config: CollectConfig(ignoreHidden: options.ignoreHidden,
                                  ignoreEmpty: options.ignoreEmpty,
                                  minSize: options.minSize),
            progress: progress, isCancelled: isCancelled)
        progress("Found \(collected.files.count) files. Grouping by size…", nil)
        var unreadable = collected.unreadable
        let groups = try exactGroups(files: collected.files, progress: progress,
                                     isCancelled: isCancelled, unreadable: &unreadable)
        return ScanResult(groups: groups, scanned: collected.files.count,
                          unreadable: unreadable)
    }

    /// Copies across the Mac: every file in the selected folder (and its
    /// subfolders) is a source file; the search roots are scanned for exact
    /// copies of those files anywhere else. Only groups with at least one
    /// source file AND at least one outside copy are returned.
    static func scanAcross(source: URL, searchRoots: [URL], options: ScanOptions,
                           progress: @escaping (String, Double?) -> Void,
                           isCancelled: @escaping () -> Bool) throws -> ScanResult {
        progress("Collecting files in \(source.lastPathComponent)…", nil)
        let sourceCollected = try collect(
            roots: [source],
            config: CollectConfig(ignoreHidden: options.ignoreHidden,
                                  ignoreEmpty: options.ignoreEmpty,
                                  minSize: options.minSize,
                                  markSource: true),
            progress: progress, isCancelled: isCancelled)
        let sourceFiles = sourceCollected.files
        let sourceSizes = Set(sourceFiles.map { $0.size })
        let sourcePaths = Set(sourceFiles.map { canonical($0.url) })
        progress("\(sourceFiles.count) source files. Scanning the rest of your Mac for copies…", nil)

        let outside = try collect(
            roots: searchRoots,
            config: CollectConfig(ignoreHidden: options.ignoreHidden,
                                  ignoreEmpty: options.ignoreEmpty,
                                  minSize: options.minSize,
                                  sizeFilter: sourceSizes,
                                  excludePaths: sourcePaths,
                                  pruneLibrary: !options.includeLibrary,
                                  pruneNoise: true),
            progress: progress, isCancelled: isCancelled)
        progress("Checked \(outside.examined) files across your Mac; \(outside.files.count) share a size with a source file. Hashing…", 0)

        // Only source files that could have an outside copy need hashing.
        let outsideSizes = Set(outside.files.map { $0.size })
        let sourceCandidates = sourceFiles.filter { outsideSizes.contains($0.size) }
        var unreadable = sourceCollected.unreadable + outside.unreadable
        let allGroups = try exactGroups(files: sourceCandidates + outside.files,
                                        progress: progress, isCancelled: isCancelled,
                                        unreadable: &unreadable)
        let groups = allGroups.filter { !$0.sourceFiles.isEmpty && !$0.outsideFiles.isEmpty }
        return ScanResult(groups: groups, scanned: sourceFiles.count,
                          searched: outside.examined, unreadable: unreadable)
    }

    /// Staged exact matching: size -> sample hash -> full SHA-256.
    private static func exactGroups(files: [FoundFile],
                                    progress: @escaping (String, Double?) -> Void,
                                    isCancelled: @escaping () -> Bool,
                                    unreadable: inout Int) throws -> [DuplicateGroup] {
        var bySize: [Int64: [FoundFile]] = [:]
        for f in files { bySize[f.size, default: []].append(f) }
        let candidates = bySize.values.filter { $0.count > 1 }.flatMap { $0 }

        var bySample: [String: [FoundFile]] = [:]
        for (i, f) in candidates.enumerated() {
            if isCancelled() { throw ScanError.cancelled }
            let key: String
            if f.size <= 196_608 {
                key = "small:\(f.size)"
            } else if let sample = sampleHash(f) {
                key = "\(f.size):\(sample)"
            } else {
                unreadable += 1
                continue
            }
            bySample[key, default: []].append(f)
            if i % 25 == 0 {
                progress("Checking likely matches… \(f.url.lastPathComponent)",
                         Double(i) / Double(max(candidates.count, 1)))
            }
        }
        let finalists = bySample.values.filter { $0.count > 1 }.flatMap { $0 }

        var byHash: [String: DuplicateGroup] = [:]
        for (i, f) in finalists.enumerated() {
            if isCancelled() { throw ScanError.cancelled }
            progress("Hashing \(f.url.lastPathComponent)…",
                     Double(i) / Double(max(finalists.count, 1)))
            guard let hash = fullHash(f, isCancelled: isCancelled) else {
                if isCancelled() { throw ScanError.cancelled }
                unreadable += 1
                continue
            }
            let key = "\(f.size):\(hash)"
            if byHash[key] == nil {
                byHash[key] = DuplicateGroup(hash: hash, size: f.size, files: [])
            }
            byHash[key]?.files.append(f)
        }

        var groups = byHash.values.filter { $0.files.count > 1 }
        for i in groups.indices {
            // Source files first, then outside copies, each A–Z.
            groups[i].files.sort {
                $0.isSource != $1.isSource ? $0.isSource : $0.url.path < $1.url.path
            }
        }
        groups.sort { $0.wasted != $1.wasted ? $0.wasted > $1.wasted : $0.size > $1.size }
        return groups
    }

    private static func hex(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func sampleHash(_ f: FoundFile) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: f.url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        hasher.update(data: Data("size:\(f.size);".utf8))
        let chunk: Int64 = 65_536
        for start in [Int64(0), max(0, f.size / 2 - chunk / 2), max(0, f.size - chunk)] {
            do {
                try handle.seek(toOffset: UInt64(start))
                guard let data = try handle.read(upToCount: Int(chunk)) else { return nil }
                hasher.update(data: data)
            } catch { return nil }
        }
        return hex(hasher.finalize())
    }

    private static func fullHash(_ f: FoundFile, isCancelled: () -> Bool) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: f.url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            if isCancelled() { return nil }
            do {
                guard let data = try handle.read(upToCount: 1_048_576), !data.isEmpty else { break }
                hasher.update(data: data)
            } catch { return nil }
        }
        return hex(hasher.finalize())
    }
}

// MARK: - View model

@MainActor
final class Model: ObservableObject {
    @Published var folder: URL?
    @Published var scanning = false
    @Published var progressText = ""
    @Published var progressValue: Double?
    @Published var groups: [DuplicateGroup] = []
    @Published var scanned = 0
    @Published var searched = 0
    @Published var unreadable = 0
    @Published var mode: ScanMode = .within
    @Published var scope: SearchScope = .wholeMac
    @Published var customSearchFolder: URL?
    @Published var includeLibrary = false
    @Published var hasScanned = false
    @Published var search = ""
    @Published var ignoreHidden = true
    @Published var ignoreEmpty = true
    @Published var minSize: Int64 = 0
    @Published var keepRule: KeepRule = .oldest
    @Published var message: String?

    private var task: Task<Void, Never>?
    private var lastProgressUpdate = Date.distantPast

    var extraCopies: Int {
        mode == .across
            ? groups.reduce(0) { $0 + $1.outsideFiles.count }
            : groups.reduce(0) { $0 + $1.files.count - 1 }
    }
    var reclaimable: Int64 { groups.reduce(0) { $0 + $1.wasted } }
    var filteredGroups: [DuplicateGroup] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return groups }
        return groups.filter { g in g.files.contains { $0.url.path.lowercased().contains(q) } }
    }
    var duplicateFiles: [FoundFile] {
        if mode == .across {
            // Source-folder files are always kept; only outside copies go.
            return groups.flatMap { $0.outsideFiles }
        }
        return groups.flatMap { g in
            let keep = keepFile(in: g, rule: keepRule)
            return g.files.filter { $0 != keep }
        }
    }

    var searchRoots: [URL] {
        switch scope {
        case .wholeMac: return Scanner.wholeMacRoots()
        case .home: return [FileManager.default.homeDirectoryForCurrentUser]
        case .custom: return customSearchFolder.map { [$0] } ?? []
        }
    }

    func chooseSearchFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Search Here"
        panel.message = "Choose the folder to search for copies of the selected folder's files."
        if panel.runModal() == .OK, let url = panel.url {
            customSearchFolder = url
            scope = .custom
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan Folder"
        panel.message = mode == .across
            ? "Choose the source folder. Every file in it (and its subfolders) will be checked for exact copies across your Mac."
            : "Choose a folder to scan for duplicate files. Everything stays on this Mac."
        if panel.runModal() == .OK, let url = panel.url {
            scan(url)
        }
    }

    func scan(_ url: URL) {
        folder = url
        scanning = true
        hasScanned = false
        groups = []
        progressText = "Scanning \(url.path)…"
        progressValue = nil
        let options = ScanOptions(ignoreHidden: ignoreHidden,
                                  ignoreEmpty: ignoreEmpty, minSize: minSize,
                                  includeLibrary: includeLibrary)
        let mode = self.mode
        let roots = searchRoots
        if mode == .across && roots.isEmpty {
            scanning = false
            message = "Choose a folder to search in first (Search scope → Choose folder…)."
            return
        }
        task?.cancel()
        task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let progress: (String, Double?) -> Void = { text, value in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if Date().timeIntervalSince(self.lastProgressUpdate) > 0.1 || value == nil {
                            self.lastProgressUpdate = Date()
                            self.progressText = text
                            self.progressValue = value
                        }
                    }
                }
                let result = mode == .across
                    ? try Scanner.scanAcross(source: url, searchRoots: roots, options: options,
                                             progress: progress,
                                             isCancelled: { Task.isCancelled })
                    : try Scanner.scan(root: url, options: options,
                                       progress: progress,
                                       isCancelled: { Task.isCancelled })
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.groups = result.groups
                    self.scanned = result.scanned
                    self.searched = result.searched
                    self.unreadable = result.unreadable
                    self.scanning = false
                    self.hasScanned = true
                    self.progressText = ""
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.scanning = false
                    self.progressText = ""
                    if !(error is ScanError) {
                        self.message = "Scan failed: \(error.localizedDescription)"
                    }
                }
            }
        }
    }

    func cancelScan() { task?.cancel() }

    func reveal(_ file: FoundFile) {
        NSWorkspace.shared.activateFileViewerSelecting([file.url])
    }

    func copyPaths() {
        let paths = duplicateFiles.map { $0.url.path }.joined(separator: "\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths, forType: .string)
        message = mode == .across
            ? "\(duplicateFiles.count) outside-copy paths copied."
            : "\(duplicateFiles.count) duplicate paths copied."
    }

    func exportCSV() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "duplicates.csv"
        panel.allowedContentTypes = [.commaSeparatedText]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        var lines = ["group,sha256,size_bytes,role,modified,path"]
        let iso = ISO8601DateFormatter()
        for (i, g) in groups.enumerated() {
            let keep = keepFile(in: g, rule: keepRule)
            for f in g.files {
                let role = mode == .across
                    ? (f.isSource ? "source" : "outside_copy")
                    : (f == keep ? "keep" : "duplicate")
                let cells = ["\(i + 1)", g.hash, "\(g.size)", role,
                             iso.string(from: f.modified), f.url.path]
                lines.append(cells.map(csvCell).joined(separator: ","))
            }
        }
        do {
            try (lines.joined(separator: "\n") + "\n").write(to: url, atomically: true, encoding: .utf8)
            message = "Saved \(url.lastPathComponent)."
        } catch {
            message = "Could not save CSV: \(error.localizedDescription)"
        }
    }

    private func csvCell(_ v: String) -> String {
        v.contains(",") || v.contains("\"") || v.contains("\n")
            ? "\"" + v.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : v
    }

    func moveDuplicatesToTrash() {
        let dupes = duplicateFiles
        var trashed = Set<String>()
        var failures = 0
        for f in dupes {
            do {
                try FileManager.default.trashItem(at: f.url, resultingItemURL: nil)
                trashed.insert(f.url.path)
            } catch { failures += 1 }
        }
        groups = groups.compactMap { g in
            var g = g
            g.files = g.files.filter { !trashed.contains($0.url.path) }
            if mode == .across {
                return (!g.sourceFiles.isEmpty && !g.outsideFiles.isEmpty) ? g : nil
            }
            return g.files.count > 1 ? g : nil
        }
        message = failures == 0
            ? (mode == .across
                ? "Moved \(trashed.count) outside copies to the Trash. Files in the selected folder were not touched."
                : "Moved \(trashed.count) duplicates to the Trash. The kept copies were not touched.")
            : "Moved \(trashed.count) to the Trash; \(failures) could not be moved."
    }
}

// MARK: - Views

struct ContentView: View {
    @StateObject private var model = Model()
    @State private var confirmTrash = false
    @State private var dropTargeted = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            Picker("Mode", selection: $model.mode) {
                ForEach(ScanMode.allCases) { mode in Text(mode.rawValue).tag(mode) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(model.scanning)
            if model.mode == .across { scopeRow }
            options
            if model.scanning { progress }
            if model.hasScanned { summary; toolbar; results }
            Spacer(minLength: 0)
            Text("Runs fully on this Mac — no network, no uploads. Files are compared by exact contents (SHA-256), not just by name.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(minWidth: 760, minHeight: 560)
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            guard let provider = providers.first else { return false }
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                guard let url else { return }
                var isDir: ObjCBool = false
                FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
                let target = isDir.boolValue ? url : url.deletingLastPathComponent()
                Task { @MainActor in model.scan(target) }
            }
            return true
        }
        .overlay {
            if dropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.accentColor, lineWidth: 3)
                    .padding(6)
            }
        }
        .alert("Duplicate File Finder", isPresented: Binding(
            get: { model.message != nil },
            set: { if !$0 { model.message = nil } })) {
            Button("OK", role: .cancel) { model.message = nil }
        } message: {
            Text(model.message ?? "")
        }
        .confirmationDialog(
            model.mode == .across
                ? "Move \(model.duplicateFiles.count) outside copies to the Trash?"
                : "Move \(model.duplicateFiles.count) duplicates to the Trash?",
            isPresented: $confirmTrash, titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) { model.moveDuplicatesToTrash() }
            Button("Cancel", role: .cancel) {}
        } message: {
            if model.mode == .across {
                Text("This reclaims \(formatBytes(model.reclaimable)). Files in the selected folder are kept; only copies found elsewhere on your Mac are trashed. Trashed files can be restored from the Trash.")
            } else {
                Text("This reclaims \(formatBytes(model.reclaimable)). One copy of each file is kept (\(model.keepRule.rawValue.lowercased())). Trashed files can be restored from the Trash.")
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Duplicate File Finder").font(.largeTitle.bold())
                Text(model.folder?.path ?? (model.mode == .across
                    ? "Pick a source folder — every file in it and its subfolders will be checked for exact copies across your Mac."
                    : "Pick a folder, or drag one onto this window. Subfolders are included."))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            if model.scanning {
                Button("Cancel", role: .cancel) { model.cancelScan() }
            } else {
                if let folder = model.folder {
                    Button("Scan Again") { model.scan(folder) }
                        .controlSize(.large)
                }
                Button("Select Folder…") { model.chooseFolder() }
                    .keyboardShortcut("o", modifiers: .command)
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
            }
        }
    }

    private var scopeRow: some View {
        HStack(spacing: 14) {
            Picker("Search scope", selection: $model.scope) {
                ForEach(SearchScope.allCases) { scope in Text(scope.rawValue).tag(scope) }
            }
            .fixedSize()
            if model.scope == .custom {
                Button(model.customSearchFolder?.path ?? "Choose search folder…") {
                    model.chooseSearchFolder()
                }
                .lineLimit(1)
            }
            Toggle("Include Library & app data", isOn: $model.includeLibrary)
            Spacer()
        }
        .disabled(model.scanning)
    }

    private var options: some View {
        HStack(spacing: 18) {
            Toggle("Ignore hidden files", isOn: $model.ignoreHidden)
            Toggle("Ignore empty files", isOn: $model.ignoreEmpty)
            Picker("Minimum size", selection: $model.minSize) {
                Text("Any size").tag(Int64(0))
                Text("1 KB").tag(Int64(1_024))
                Text("100 KB").tag(Int64(102_400))
                Text("1 MB").tag(Int64(1_048_576))
                Text("10 MB").tag(Int64(10_485_760))
                Text("100 MB").tag(Int64(104_857_600))
            }
            .fixedSize()
            if model.mode == .within {
                Picker("Keep", selection: $model.keepRule) {
                    ForEach(KeepRule.allCases) { rule in Text(rule.rawValue).tag(rule) }
                }
                .fixedSize()
            }
            Spacer()
        }
        .disabled(model.scanning)
    }

    private var progress: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let value = model.progressValue {
                ProgressView(value: value)
            } else {
                ProgressView()
            }
            Text(model.progressText)
                .font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var summary: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 12) {
                stat("\(model.scanned)", model.mode == .across ? "source files" : "files scanned")
                stat("\(model.groups.count)", "duplicate groups")
                stat("\(model.extraCopies)", model.mode == .across ? "copies elsewhere" : "extra copies")
                stat(formatBytes(model.reclaimable), "reclaimable")
            }
            if model.mode == .across {
                Text("Searched \(model.searched) files across your Mac. System folders, app bundles and the Photos library are not searched inside\(model.includeLibrary ? "" : "; Library & app data excluded").")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private func stat(_ value: String, _ label: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title2.bold())
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            TextField("Filter by name or path…", text: $model.search)
                .textFieldStyle(.roundedBorder)
            Button("Export CSV") { model.exportCSV() }
                .disabled(model.groups.isEmpty)
            Button(model.mode == .across ? "Copy Outside Paths" : "Copy Duplicate Paths") { model.copyPaths() }
                .disabled(model.groups.isEmpty)
            Button(model.mode == .across ? "Move Outside Copies to Trash…" : "Move Duplicates to Trash…",
                   role: .destructive) { confirmTrash = true }
                .disabled(model.groups.isEmpty)
        }
    }

    private var results: some View {
        Group {
            if model.groups.isEmpty {
                Text(model.mode == .across
                    ? "No copies of the \(model.scanned) source files were found elsewhere on your Mac."
                    : "No exact duplicates found in \(model.scanned) scanned files.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                List {
                    ForEach(model.filteredGroups) { group in
                        Section {
                            ForEach(group.files) { file in
                                fileRow(file, group: group)
                            }
                        } header: {
                            if model.mode == .across {
                                Text("\(group.sourceFiles.count) in selected folder + \(group.outsideFiles.count) elsewhere × \(formatBytes(group.size)) — reclaim \(formatBytes(group.wasted))")
                            } else {
                                Text("\(group.files.count) copies × \(formatBytes(group.size)) — reclaim \(formatBytes(group.wasted))")
                            }
                        }
                    }
                }
                .listStyle(.inset)
                if model.unreadable > 0 {
                    Text("\(model.unreadable) file(s) could not be read and were skipped.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func fileRow(_ file: FoundFile, group: DuplicateGroup) -> some View {
        let isKeep = model.mode == .across ? file.isSource
            : file == keepFile(in: group, rule: model.keepRule)
        let badge = model.mode == .across ? (file.isSource ? "SOURCE" : "COPY")
            : (isKeep ? "KEEP" : "DUPLICATE")
        return HStack(spacing: 10) {
            Text(badge)
                .font(.caption2.bold())
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(isKeep ? Color.green.opacity(0.18) : Color.orange.opacity(0.2))
                .foregroundStyle(isKeep ? Color.green : Color.orange)
                .clipShape(Capsule())
            VStack(alignment: .leading, spacing: 1) {
                Text(file.url.lastPathComponent).lineLimit(1)
                Text(file.url.path)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text(file.modified, format: .dateTime.year().month().day())
                .font(.caption).foregroundStyle(.secondary)
            Button("Reveal") { model.reveal(file) }
                .controlSize(.small)
        }
        .contextMenu {
            Button("Reveal in Finder") { model.reveal(file) }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.url.path, forType: .string)
            }
        }
    }
}

// MARK: - App entry (GUI, plus --scan CLI mode for testing)

@main
struct DuplicateFileFinderApp: App {
    init() {
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--scan-across"), i + 1 < args.count {
            // --scan-across <source-folder> [--scope whole|home|<folder>]
            //                               [--include-hidden] [--include-library]
            var options = ScanOptions()
            options.ignoreHidden = !args.contains("--include-hidden")
            options.includeLibrary = args.contains("--include-library")
            // NOTE: build with -Onone (see build-mac-app.sh). swiftc -O
            // (Swift 6.0.3) miscompiles this roots computation and the
            // scan silently searches nothing.
            let scopeValue = args.firstIndex(of: "--scope").flatMap {
                $0 + 1 < args.count ? args[$0 + 1] : nil
            }
            let roots: [URL]
            if scopeValue == "home" {
                roots = [FileManager.default.homeDirectoryForCurrentUser]
            } else if let scopeValue, scopeValue != "whole" {
                roots = [URL(fileURLWithPath: scopeValue)]
            } else {
                roots = Scanner.wholeMacRoots()
            }
            let source = URL(fileURLWithPath: args[i + 1])
            if ProcessInfo.processInfo.environment["DFF_DEBUG"] == "1" {
                FileHandle.standardError.write(Data("cli args=\(args) roots=\(roots.map { $0.path })\n".utf8))
            }
            do {
                let result = try Scanner.scanAcross(source: source, searchRoots: roots,
                                                    options: options,
                                                    progress: { _, _ in },
                                                    isCancelled: { false })
                let copies = result.groups.reduce(0) { $0 + $1.outsideFiles.count }
                let wasted = result.groups.reduce(Int64(0)) { $0 + $1.wasted }
                print("source=\(result.scanned) searched=\(result.searched) groups=\(result.groups.count) outside_copies=\(copies) wasted=\(wasted) unreadable=\(result.unreadable)")
                for g in result.groups {
                    print("GROUP size=\(g.size) source=\(g.sourceFiles.count) outside=\(g.outsideFiles.count) hash=\(g.hash)")
                    for f in g.files {
                        print("\(f.isSource ? "SOURCE" : "COPY") \(f.url.path)")
                    }
                }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("scan-across failed: \(error)\n".utf8))
                exit(2)
            }
        }
        if let i = args.firstIndex(of: "--scan"), i + 1 < args.count {
            var options = ScanOptions()
            options.ignoreHidden = !args.contains("--include-hidden")
            options.ignoreEmpty = !args.contains("--include-empty")
            let root = URL(fileURLWithPath: args[i + 1])
            do {
                let result = try Scanner.scan(root: root, options: options,
                                              progress: { _, _ in },
                                              isCancelled: { false })
                let copies = result.groups.reduce(0) { $0 + $1.files.count - 1 }
                let wasted = result.groups.reduce(Int64(0)) { $0 + $1.wasted }
                print("scanned=\(result.scanned) groups=\(result.groups.count) copies=\(copies) wasted=\(wasted) unreadable=\(result.unreadable)")
                for g in result.groups {
                    print("GROUP size=\(g.size) copies=\(g.files.count) hash=\(g.hash)")
                    let keep = keepFile(in: g, rule: .oldest)
                    for f in g.files {
                        print("\(f == keep ? "KEEP" : "DUPLICATE") \(f.url.path)")
                    }
                }
                exit(0)
            } catch {
                FileHandle.standardError.write(Data("scan failed: \(error)\n".utf8))
                exit(2)
            }
        }
    }

    var body: some Scene {
        WindowGroup("Duplicate File Finder") {
            ContentView()
        }
        .windowResizability(.contentMinSize)
    }
}
