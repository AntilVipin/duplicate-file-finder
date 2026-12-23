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
}

struct DuplicateGroup: Identifiable {
    var id: String { hash }
    let hash: String
    let size: Int64
    var files: [FoundFile]
    var wasted: Int64 { size * Int64(max(files.count - 1, 0)) }
}

struct ScanOptions {
    var ignoreHidden = true
    var ignoreEmpty = true
    var minSize: Int64 = 0
}

struct ScanResult {
    var groups: [DuplicateGroup]
    var scanned: Int
    var unreadable: Int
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
    static func scan(root: URL, options: ScanOptions,
                     progress: @escaping (String, Double?) -> Void,
                     isCancelled: @escaping () -> Bool) throws -> ScanResult {
        let fm = FileManager.default
        var enumOptions: FileManager.DirectoryEnumerationOptions = [.skipsPackageDescendants]
        if options.ignoreHidden { enumOptions.insert(.skipsHiddenFiles) }
        let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey,
                                      .fileSizeKey, .contentModificationDateKey]
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: keys,
                                             options: enumOptions) else {
            return ScanResult(groups: [], scanned: 0, unreadable: 0)
        }
        var files: [FoundFile] = []
        var unreadable = 0
        for case let url as URL in enumerator {
            if isCancelled() { throw ScanError.cancelled }
            guard let values = try? url.resourceValues(forKeys: Set(keys)),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let size = values.fileSize else { continue }
            let size64 = Int64(size)
            if options.ignoreEmpty && size64 == 0 { continue }
            if size64 < options.minSize { continue }
            files.append(FoundFile(url: url, size: size64,
                                   modified: values.contentModificationDate ?? .distantPast))
        }
        progress("Found \(files.count) files. Grouping by size…", nil)

        var bySize: [Int64: [FoundFile]] = [:]
        for f in files { bySize[f.size, default: []].append(f) }
        let candidates = bySize.values.filter { $0.count > 1 }.flatMap { $0 }
        progress("\(candidates.count) files share a size with another file. Checking contents…", 0)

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
            groups[i].files.sort { $0.url.path < $1.url.path }
        }
        groups.sort { $0.wasted != $1.wasted ? $0.wasted > $1.wasted : $0.size > $1.size }
        return ScanResult(groups: groups, scanned: files.count, unreadable: unreadable)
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
    @Published var unreadable = 0
    @Published var hasScanned = false
    @Published var search = ""
    @Published var ignoreHidden = true
    @Published var ignoreEmpty = true
    @Published var minSize: Int64 = 0
    @Published var keepRule: KeepRule = .oldest
    @Published var message: String?

    private var task: Task<Void, Never>?
    private var lastProgressUpdate = Date.distantPast

    var extraCopies: Int { groups.reduce(0) { $0 + $1.files.count - 1 } }
    var reclaimable: Int64 { groups.reduce(0) { $0 + $1.wasted } }
    var filteredGroups: [DuplicateGroup] {
        let q = search.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return groups }
        return groups.filter { g in g.files.contains { $0.url.path.lowercased().contains(q) } }
    }
    var duplicateFiles: [FoundFile] {
        groups.flatMap { g in
            let keep = keepFile(in: g, rule: keepRule)
            return g.files.filter { $0 != keep }
        }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Scan Folder"
        panel.message = "Choose a folder to scan for duplicate files. Everything stays on this Mac."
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
                                  ignoreEmpty: ignoreEmpty, minSize: minSize)
        task?.cancel()
        task = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let result = try Scanner.scan(root: url, options: options,
                    progress: { text, value in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            if Date().timeIntervalSince(self.lastProgressUpdate) > 0.1 || value == nil {
                                self.lastProgressUpdate = Date()
                                self.progressText = text
                                self.progressValue = value
                            }
                        }
                    },
                    isCancelled: { Task.isCancelled })
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.groups = result.groups
                    self.scanned = result.scanned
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
        message = "\(duplicateFiles.count) duplicate paths copied."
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
                let cells = ["\(i + 1)", g.hash, "\(g.size)",
                             f == keep ? "keep" : "duplicate",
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
            return g.files.count > 1 ? g : nil
        }
        message = failures == 0
            ? "Moved \(trashed.count) duplicates to the Trash. The kept copies were not touched."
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
            "Move \(model.duplicateFiles.count) duplicates to the Trash?",
            isPresented: $confirmTrash, titleVisibility: .visible) {
            Button("Move to Trash", role: .destructive) { model.moveDuplicatesToTrash() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This reclaims \(formatBytes(model.reclaimable)). One copy of each file is kept (\(model.keepRule.rawValue.lowercased())). Trashed files can be restored from the Trash.")
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Duplicate File Finder").font(.largeTitle.bold())
                Text(model.folder?.path ?? "Pick a folder, or drag one onto this window. Subfolders are included.")
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer()
            if model.scanning {
                Button("Cancel", role: .cancel) { model.cancelScan() }
            } else {
                Button("Select Folder…") { model.chooseFolder() }
                    .keyboardShortcut("o", modifiers: .command)
                    .controlSize(.large)
                    .buttonStyle(.borderedProminent)
            }
        }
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
            Picker("Keep", selection: $model.keepRule) {
                ForEach(KeepRule.allCases) { rule in Text(rule.rawValue).tag(rule) }
            }
            .fixedSize()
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
        HStack(spacing: 12) {
            stat("\(model.scanned)", "files scanned")
            stat("\(model.groups.count)", "duplicate groups")
            stat("\(model.extraCopies)", "extra copies")
            stat(formatBytes(model.reclaimable), "reclaimable")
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
            Button("Copy Duplicate Paths") { model.copyPaths() }
                .disabled(model.groups.isEmpty)
            Button("Move Duplicates to Trash…", role: .destructive) { confirmTrash = true }
                .disabled(model.groups.isEmpty)
        }
    }

    private var results: some View {
        Group {
            if model.groups.isEmpty {
                Text("No exact duplicates found in \(model.scanned) scanned files.")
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
                            Text("\(group.files.count) copies × \(formatBytes(group.size)) — reclaim \(formatBytes(group.wasted))")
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
        let isKeep = file == keepFile(in: group, rule: model.keepRule)
        return HStack(spacing: 10) {
            Text(isKeep ? "KEEP" : "DUPLICATE")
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
