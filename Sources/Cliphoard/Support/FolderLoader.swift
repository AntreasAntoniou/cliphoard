import AppKit
import Foundation

/// Scans a user-chosen local folder for files to load into Cliphoard as searchable,
/// pasteable `.file` clips, plus owns the multi-file copy preference.
enum FolderLoader {
    static let maxCopiedFiles = 256
    static let maxFilesPerLoad = 500
    static let maxDepth = 8
    static let splitMultiFileDefaultsKey = "splitMultiFileCopies"

    /// Default `true`: copying several files in Finder creates one searchable, pasteable
    /// card per file. Turning this off keeps multi-file copies as a single grouped clip.
    static var splitMultiFileCopies: Bool {
        get {
            guard UserDefaults.standard.object(forKey: splitMultiFileDefaultsKey) != nil else { return true }
            return UserDefaults.standard.bool(forKey: splitMultiFileDefaultsKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: splitMultiFileDefaultsKey)
        }
    }

    struct ScanResult: Equatable {
        let files: [String]
        let truncated: Bool
        let skippedHiddenOrSystem: Int
        let skippedSymlinks: Int
        let skippedNoiseDirs: Int
        let skippedErrors: Int

        var totalSkipped: Int {
            skippedHiddenOrSystem + skippedSymlinks + skippedNoiseDirs + skippedErrors
        }
    }

    struct BatchLoadResult: Equatable {
        let added: Int
        let updated: Int
        let deduplicated: Int
        let trimmed: Int
    }

    private static let noiseDirectories: Set<String> = [
        ".git", ".hg", ".svn", "node_modules", ".venv", "venv", "__pycache__",
        "bin", "obj", "target", "dist", "build", ".build", ".next", ".nuxt",
        ".cache", "deriveddata", ".pytest_cache", ".mypy_cache", ".tox",
    ]

    private static let noiseFiles: Set<String> = [
        ".ds_store", "thumbs.db", "desktop.ini", "ehthumbs.db",
    ]

    static func sanitizeFolderTag(for folderURL: URL) -> String? {
        let raw = folderURL.lastPathComponent
        guard !raw.isEmpty, raw != "/" else { return nil }
        var out = ""
        out.reserveCapacity(min(raw.count, 40))
        var lastDash = false
        for scalar in raw.lowercased().unicodeScalars {
            let isAllowed = (scalar.value >= 97 && scalar.value <= 122) // a-z
                || (scalar.value >= 48 && scalar.value <= 57)           // 0-9
                || scalar.value == 95                                   // _
            if isAllowed {
                out.unicodeScalars.append(scalar)
                lastDash = false
            } else if !lastDash, !out.isEmpty {
                out.append("-")
                lastDash = true
            }
            if out.count >= 40 { break }
        }
        let cleaned = out.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return cleaned.isEmpty ? nil : String(cleaned.prefix(40))
    }

    static func scan(
        folderURL: URL,
        includeSubfolders: Bool,
        maxFiles: Int = maxFilesPerLoad,
        maxDepth: Int = maxDepth
    ) throws -> ScanResult {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
            throw CocoaError(.fileNoSuchFile)
        }

        let limit = max(1, min(maxFiles, maxFilesPerLoad))
        let depthLimit = max(0, min(maxDepth, Self.maxDepth))
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .isHiddenKey]

        var files: [String] = []
        var truncated = false
        var skippedHidden = 0
        var skippedSymlinks = 0
        var skippedNoise = 0
        var skippedErrors = 0

        var queue: [(url: URL, depth: Int)] = [(folderURL.standardizedFileURL, 0)]
        var index = 0

        while index < queue.count {
            let current = queue[index]
            index += 1

            let entries: [URL]
            do {
                entries = try fm.contentsOfDirectory(
                    at: current.url,
                    includingPropertiesForKeys: keys,
                    options: []
                )
            } catch {
                skippedErrors += 1
                continue
            }

            let sorted = entries.sorted { lhs, rhs in
                let cmp = lhs.lastPathComponent.caseInsensitiveCompare(rhs.lastPathComponent)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return lhs.lastPathComponent < rhs.lastPathComponent
            }

            for entry in sorted {
                let name = entry.lastPathComponent
                let lowerName = name.lowercased()
                let values: URLResourceValues
                do {
                    values = try entry.resourceValues(forKeys: Set(keys))
                } catch {
                    skippedErrors += 1
                    continue
                }

                if values.isSymbolicLink == true {
                    skippedSymlinks += 1
                    continue
                }

                if values.isDirectory == true {
                    guard includeSubfolders else { continue }
                    if noiseDirectories.contains(lowerName) {
                        skippedNoise += 1
                        continue
                    }
                    if values.isHidden == true || name.hasPrefix(".") {
                        skippedHidden += 1
                        continue
                    }
                    if current.depth < depthLimit {
                        queue.append((entry, current.depth + 1))
                    }
                    continue
                }

                if noiseFiles.contains(lowerName) || values.isHidden == true || name.hasPrefix(".") {
                    skippedHidden += 1
                    continue
                }

                guard values.isRegularFile == true else {
                    skippedErrors += 1
                    continue
                }

                let path = entry.path
                guard !path.isEmpty, path.count <= 32768 else {
                    skippedErrors += 1
                    continue
                }

                if files.count >= limit {
                    truncated = true
                    return ScanResult(
                        files: files,
                        truncated: truncated,
                        skippedHiddenOrSystem: skippedHidden,
                        skippedSymlinks: skippedSymlinks,
                        skippedNoiseDirs: skippedNoise,
                        skippedErrors: skippedErrors
                    )
                }
                files.append(path)
            }
        }

        return ScanResult(
            files: files,
            truncated: truncated,
            skippedHiddenOrSystem: skippedHidden,
            skippedSymlinks: skippedSymlinks,
            skippedNoiseDirs: skippedNoise,
            skippedErrors: skippedErrors
        )
    }

    static func makeFileClip(path: String, sourceApp: String?, tag: String? = nil) -> ClipItem {
        let item = ClipItem(kind: .file, text: path)
        item.filePath = path
        item.sourceApp = sourceApp
        if let tag, !tag.isEmpty {
            item.userTags = [tag]
        }
        return item
    }

    static func makeGroupedFileClip(paths: [String], sourceApp: String?) -> ClipItem? {
        guard let first = paths.first else { return nil }
        let item = ClipItem(kind: .file, text: paths.joined(separator: "\n"))
        item.filePath = first
        item.sourceApp = sourceApp
        return item
    }
}

@MainActor
enum FolderLoaderUI {
    @MainActor
    private final class AlertState: NSObject {
        let folderURL: URL
        let store: ClipStore
        let folderTag: String?
        let statusLabel: NSTextField
        let detailLabel: NSTextField
        let includeSubfoldersButton: NSButton
        let tagFilesButton: NSButton
        let liftLimitButton: NSButton
        let loadButton: NSButton
        var scan: FolderLoader.ScanResult

        init(
            folderURL: URL,
            store: ClipStore,
            folderTag: String?,
            initialScan: FolderLoader.ScanResult,
            statusLabel: NSTextField,
            detailLabel: NSTextField,
            includeSubfoldersButton: NSButton,
            tagFilesButton: NSButton,
            liftLimitButton: NSButton,
            loadButton: NSButton
        ) {
            self.folderURL = folderURL
            self.store = store
            self.folderTag = folderTag
            self.scan = initialScan
            self.statusLabel = statusLabel
            self.detailLabel = detailLabel
            self.includeSubfoldersButton = includeSubfoldersButton
            self.tagFilesButton = tagFilesButton
            self.liftLimitButton = liftLimitButton
            self.loadButton = loadButton
        }

        @objc func toggleSubfolders(_ sender: NSButton) {
            let includeSubfolders = sender.state == .on
            if let refreshed = DistributionChannel.withSecurityScopedAccess(to: folderURL, {
                try? FolderLoader.scan(folderURL: folderURL, includeSubfolders: includeSubfolders)
            }) {
                scan = refreshed
            }
            refresh()
        }

        func refresh() {
            let total = scan.files.count
            let existingPaths = Set(store.items.filter { $0.kind == .file }.compactMap { $0.filePath })
            let fresh = scan.files.filter { !existingPaths.contains($0) }.count
            let already = total - fresh

            if total == 0 {
                statusLabel.stringValue = includeSubfoldersButton.state == .on
                    ? "No loadable files were found in this folder or its subfolders."
                    : "No loadable files were found at the top level. Try enabling \"Include subfolders\"."
                loadButton.title = "Load"
                loadButton.isEnabled = false
            } else {
                statusLabel.stringValue = already == 0
                    ? "Ready to load \(total) file\(total == 1 ? "" : "s") into Cliphoard as individual searchable cards."
                    : "Found \(total) file\(total == 1 ? "" : "s"): \(fresh) new, \(already) already in Cliphoard."
                loadButton.title = "Load \(total) File\(total == 1 ? "" : "s")"
                loadButton.isEnabled = true
            }

            var notes: [String] = []
            if scan.truncated {
                notes.append("Capped at \(FolderLoader.maxFilesPerLoad) files per load to keep Cliphoard responsive.")
            }
            if scan.totalSkipped > 0 {
                notes.append("Automatically skipped \(scan.totalSkipped) hidden, system, build-cache, or symlink entr\(scan.totalSkipped == 1 ? "y" : "ies").")
            }
            let unpinned = store.items.filter { !$0.pinned }.count
            let exceedsLimit = store.historyLimit > 0 && unpinned + fresh > store.historyLimit
            liftLimitButton.isHidden = !exceedsLimit
            if exceedsLimit {
                notes.append("Your current history limit is \(store.historyLimit) unpinned clips.")
            }
            detailLabel.stringValue = notes.joined(separator: " ")
            detailLabel.isHidden = notes.isEmpty
        }
    }

    static func pickAndLoad(store: ClipStore, model: PanelViewModel?) -> String? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.prompt = "Choose Folder"
        panel.message = "Choose a folder to load its files into Cliphoard."

        model?.isPresentingSystemPanel = true
        defer {
            model?.isPresentingSystemPanel = false
            model?.onRequestFocus?()
        }

        return ClipboardMonitor.withCaptureSuspended {
            guard panel.runModal() == .OK, let folderURL = panel.url else { return nil }

            guard let initialScan = DistributionChannel.withSecurityScopedAccess(to: folderURL, {
                try? FolderLoader.scan(folderURL: folderURL, includeSubfolders: false)
            }) else {
                return "Could not read files from \(folderURL.lastPathComponent)."
            }

            let folderName = folderURL.lastPathComponent
            let folderTag = FolderLoader.sanitizeFolderTag(for: folderURL)

            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Load folder — \(folderName)"
            alert.informativeText = folderURL.path
            let loadButton = alert.addButton(withTitle: "Load")
            alert.addButton(withTitle: "Cancel")

            let statusLabel = NSTextField(wrappingLabelWithString: "")
            statusLabel.font = .systemFont(ofSize: 12, weight: .medium)
            let detailLabel = NSTextField(wrappingLabelWithString: "")
            detailLabel.font = .systemFont(ofSize: 11)
            detailLabel.textColor = .secondaryLabelColor

            let subCheck = NSButton(
                checkboxWithTitle: "Include subfolders (up to \(FolderLoader.maxDepth) levels deep)",
                target: nil,
                action: nil
            )
            subCheck.state = .off

            let tagCheck = NSButton(
                checkboxWithTitle: folderTag.map { "Tag loaded files with #\($0)" }
                    ?? "Tag with folder name (unavailable for this folder name)",
                target: nil,
                action: nil
            )
            tagCheck.state = folderTag != nil ? .on : .off
            tagCheck.isEnabled = folderTag != nil

            let limitCheck = NSButton(
                checkboxWithTitle: "Switch history limit to Unlimited so older clips are not trimmed",
                target: nil,
                action: nil
            )
            limitCheck.state = .off
            limitCheck.isHidden = true

            let stack = NSStackView(views: [statusLabel, detailLabel, subCheck, tagCheck, limitCheck])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            stack.frame = NSRect(x: 0, y: 0, width: 380, height: 140)
            alert.accessoryView = stack

            let state = AlertState(
                folderURL: folderURL,
                store: store,
                folderTag: folderTag,
                initialScan: initialScan,
                statusLabel: statusLabel,
                detailLabel: detailLabel,
                includeSubfoldersButton: subCheck,
                tagFilesButton: tagCheck,
                liftLimitButton: limitCheck,
                loadButton: loadButton
            )
            subCheck.target = state
            subCheck.action = #selector(AlertState.toggleSubfolders(_:))
            state.refresh()

            guard alert.runModal() == .alertFirstButtonReturn, !state.scan.files.isEmpty else {
                return nil
            }

            if !limitCheck.isHidden, limitCheck.state == .on, store.historyLimit > 0 {
                store.historyLimit = 0
            }

            let appliedTag = (tagCheck.state == .on) ? folderTag : nil
            let source = "Folder: \(folderName)"
            let clips = state.scan.files.map { FolderLoader.makeFileClip(path: $0, sourceApp: source, tag: appliedTag) }
            let result = store.addBatch(clips, mergeTag: appliedTag, bumpExisting: false, playSound: true)

            let tagSuffix = appliedTag.map { " (tagged #\($0))" } ?? ""
            let capSuffix = state.scan.truncated ? " · capped at \(FolderLoader.maxFilesPerLoad)" : ""
            if result.added == 0 {
                if result.updated > 0, let tag = appliedTag {
                    return "All \(state.scan.files.count) file\(state.scan.files.count == 1 ? "" : "s") from \(folderName) were already in Cliphoard — added #\(tag) to \(result.updated)."
                }
                return "All \(state.scan.files.count) file\(state.scan.files.count == 1 ? "" : "s") from \(folderName) were already in Cliphoard."
            }
            let dedupPart = result.deduplicated > 0 ? ", \(result.deduplicated) already in history" : ""
            return "Loaded \(result.added) file\(result.added == 1 ? "" : "s") from \(folderName)\(tagSuffix)\(dedupPart)\(capSuffix)."
        }
    }
}
