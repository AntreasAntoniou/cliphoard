import AppKit
import XCTest
@testable import Cliphoard

@MainActor
final class MultiFileAndFolderTests: XCTestCase {
    private var tempDir: URL!
    private var store: ClipStore!
    private var pb: NSPasteboard!

    private final class FakeFilePasteboard: PasteboardReading {
        let urls: [URL]
        init(urls: [URL]) { self.urls = urls }
        func readObjects(forClasses classes: [AnyClass], options: [NSPasteboard.ReadingOptionKey: Any]?) -> [Any]? {
            urls
        }
        func canReadObject(forClasses classes: [AnyClass], options: [NSPasteboard.ReadingOptionKey: Any]?) -> Bool {
            false
        }
        func string(forType type: NSPasteboard.PasteboardType) -> String? { nil }
        func data(forType type: NSPasteboard.PasteboardType) -> Data? { nil }
        func readImage() -> NSImage? { nil }
    }

    override func setUp() {
        super.setUp()
        Feedback.soundEnabled = false
        UserDefaults.standard.removeObject(forKey: FolderLoader.splitMultiFileDefaultsKey)
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CliphoardMultiFileTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        store = ClipStore(directory: tempDir)
        pb = NSPasteboard(name: .init("io.antreas.cliphoard.multifile.\(UUID().uuidString)"))
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: FolderLoader.splitMultiFileDefaultsKey)
        pb.releaseGlobally()
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
        store = nil
        pb = nil
        super.tearDown()
    }

    func testSplitMultiFileDefaultsToTrueAndPersists() {
        XCTAssertTrue(FolderLoader.splitMultiFileCopies)
        FolderLoader.splitMultiFileCopies = false
        XCTAssertFalse(FolderLoader.splitMultiFileCopies)
        FolderLoader.splitMultiFileCopies = true
        XCTAssertTrue(FolderLoader.splitMultiFileCopies)
    }

    func testCaptureAllSplitsMultiFileCopyByDefault() {
        let monitor = ClipboardMonitor(store: store, pasteboard: pb)
        let urls = [
            URL(fileURLWithPath: "/tmp/alpha.txt"),
            URL(fileURLWithPath: "/tmp/beta.pdf"),
            URL(fileURLWithPath: "/tmp/gamma.png"),
            URL(fileURLWithPath: "/tmp/alpha.txt"), // duplicate URL should collapse
        ]
        let fake = FakeFilePasteboard(urls: urls)

        let split = monitor.captureAll(from: fake, splitMultiFile: true)
        XCTAssertEqual(split.count, 3)
        XCTAssertEqual(split.map(\.filePath), ["/tmp/alpha.txt", "/tmp/beta.pdf", "/tmp/gamma.png"])
        XCTAssertTrue(split.allSatisfy { $0.kind == .file && $0.filePaths.count == 1 })
    }

    func testCaptureAllGroupedModeAndDistinctSignature() {
        let monitor = ClipboardMonitor(store: store, pasteboard: pb)
        let urls = [
            URL(fileURLWithPath: "/tmp/one.txt"),
            URL(fileURLWithPath: "/tmp/two.txt"),
            URL(fileURLWithPath: "/tmp/three.txt"),
        ]
        let fake = FakeFilePasteboard(urls: urls)

        let grouped = monitor.captureAll(from: fake, splitMultiFile: false)
        XCTAssertEqual(grouped.count, 1)
        let clip = grouped[0]
        XCTAssertEqual(clip.kind, .file)
        XCTAssertEqual(clip.filePath, "/tmp/one.txt")
        XCTAssertEqual(clip.filePaths, ["/tmp/one.txt", "/tmp/two.txt", "/tmp/three.txt"])
        XCTAssertEqual(clip.fileDisplayLabel, "one.txt (+2 more)")
        XCTAssertEqual(clip.characterCountLabel, "3 files")

        let single = FolderLoader.makeFileClip(path: "/tmp/one.txt", sourceApp: nil)
        XCTAssertNotEqual(clip.signature, single.signature, "grouped multi-file clip must not collide with single-file clip")
    }

    func testCaptureAllCapsAtMaxCopiedFiles() {
        let monitor = ClipboardMonitor(store: store, pasteboard: pb)
        let urls = (1...300).map { URL(fileURLWithPath: "/tmp/file-\($0).txt") }
        let captured = monitor.captureAll(from: FakeFilePasteboard(urls: urls), splitMultiFile: true)
        XCTAssertEqual(captured.count, FolderLoader.maxCopiedFiles)
        XCTAssertEqual(captured.first?.filePath, "/tmp/file-1.txt")
        XCTAssertEqual(captured.last?.filePath, "/tmp/file-\(FolderLoader.maxCopiedFiles).txt")
    }

    func testPasterWritesAllURLsForGroupedMultiFileClip() throws {
        let f1 = tempDir.appendingPathComponent("first.txt")
        let f2 = tempDir.appendingPathComponent("second.txt")
        let f3 = tempDir.appendingPathComponent("third.txt")
        for f in [f1, f2, f3] { try Data("x".utf8).write(to: f) }

        let grouped = try XCTUnwrap(FolderLoader.makeGroupedFileClip(paths: [f1.path, f2.path, f3.path], sourceApp: "Finder"))
        XCTAssertEqual(Paster.writeToPasteboard(grouped, store: store, to: pb), .wrote)

        let written = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        XCTAssertEqual(written?.map(\.standardizedFileURL.path), [f1, f2, f3].map(\.standardizedFileURL.path))
    }

    func testSanitizeFolderTag() {
        XCTAssertEqual(
            FolderLoader.sanitizeFolderTag(for: URL(fileURLWithPath: "/Users/demo/Q4 Invoices & Receipts!")),
            "q4-invoices-receipts"
        )
        XCTAssertNil(FolderLoader.sanitizeFolderTag(for: URL(fileURLWithPath: "/")))
        let longName = String(repeating: "a", count: 60)
        XCTAssertEqual(FolderLoader.sanitizeFolderTag(for: URL(fileURLWithPath: "/tmp/\(longName)"))?.count, 40)
    }

    func testFolderScanTopLevelRecursiveSafetyAndCap() throws {
        let fm = FileManager.default
        let root = tempDir.appendingPathComponent("scan-root", isDirectory: true)
        let outside = tempDir.appendingPathComponent("scan-outside", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)

        try Data("escape".utf8).write(to: outside.appendingPathComponent("escaped.txt"))
        try Data("b".utf8).write(to: root.appendingPathComponent("b-notes.txt"))
        try Data("a".utf8).write(to: root.appendingPathComponent("a-report.md"))
        try Data("secret".utf8).write(to: root.appendingPathComponent(".env"))
        try Data("mac".utf8).write(to: root.appendingPathComponent(".DS_Store"))

        for noise in [".git", "node_modules", "__pycache__", ".build", "DerivedData"] {
            let dir = root.appendingPathComponent(noise, isDirectory: true)
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("ignored".utf8).write(to: dir.appendingPathComponent("ignored.txt"))
        }

        let sub = root.appendingPathComponent("sub", isDirectory: true)
        try fm.createDirectory(at: sub, withIntermediateDirectories: true)
        try Data("nested".utf8).write(to: sub.appendingPathComponent("nested.txt"))

        var deep = root
        for d in 1...(FolderLoader.maxDepth + 2) {
            deep = deep.appendingPathComponent("d\(d)", isDirectory: true)
            try fm.createDirectory(at: deep, withIntermediateDirectories: true)
            if d == FolderLoader.maxDepth {
                try Data("ok".utf8).write(to: deep.appendingPathComponent("at-max-depth.txt"))
            } else if d == FolderLoader.maxDepth + 1 {
                try Data("skip".utf8).write(to: deep.appendingPathComponent("too-deep.txt"))
            }
        }

        try fm.createSymbolicLink(at: root.appendingPathComponent("link-outside"), withDestinationURL: outside)
        try fm.createSymbolicLink(at: root.appendingPathComponent("link-file.txt"), withDestinationURL: outside.appendingPathComponent("escaped.txt"))

        let top = try FolderLoader.scan(folderURL: root, includeSubfolders: false)
        XCTAssertEqual(top.files.map { ($0 as NSString).lastPathComponent }, ["a-report.md", "b-notes.txt"])
        XCTAssertFalse(top.truncated)
        XCTAssertGreaterThanOrEqual(top.skippedHiddenOrSystem, 2)
        XCTAssertGreaterThanOrEqual(top.skippedSymlinks, 2)

        let rec = try FolderLoader.scan(folderURL: root, includeSubfolders: true)
        let recNames = rec.files.map { ($0 as NSString).lastPathComponent }
        XCTAssertTrue(recNames.contains("a-report.md"))
        XCTAssertTrue(recNames.contains("b-notes.txt"))
        XCTAssertTrue(recNames.contains("nested.txt"))
        XCTAssertTrue(recNames.contains("at-max-depth.txt"))
        XCTAssertFalse(recNames.contains("too-deep.txt"))
        XCTAssertFalse(recNames.contains("ignored.txt"))
        XCTAssertFalse(recNames.contains("escaped.txt"))
        XCTAssertGreaterThanOrEqual(rec.skippedNoiseDirs, 5)
        XCTAssertGreaterThanOrEqual(rec.skippedSymlinks, 2)

        let capped = try FolderLoader.scan(folderURL: root, includeSubfolders: true, maxFiles: 2)
        XCTAssertEqual(capped.files.count, 2)
        XCTAssertTrue(capped.truncated)
    }

    func testStoreAddBatchOrderingDeduplicationAndTagMerging() throws {
        try skipIfKeychainUnreachable()
        try XCTSkipIf(store.safeMode, "frozen store")
        store.historyLimit = 0

        let paths = (1...30).map { "/tmp/cliphoard-batch/file-\(String(format: "%02d", $0)).txt" }
        let clips = paths.map { FolderLoader.makeFileClip(path: $0, sourceApp: "Folder: batch") }

        let first = store.addBatch(clips, mergeTag: "batch", bumpExisting: false, playSound: false)
        XCTAssertEqual(first.added, 30)
        XCTAssertEqual(first.deduplicated, 0)
        XCTAssertEqual(store.items.count, 30)
        XCTAssertEqual(store.items.first?.filePath, paths.first)
        XCTAssertEqual(store.items.last?.filePath, paths.last)
        XCTAssertTrue(store.items.allSatisfy { $0.userTags.contains("batch") })

        // Re-loading the same paths deduplicates and merges a second tag onto existing items.
        let secondClips = paths.map { FolderLoader.makeFileClip(path: $0, sourceApp: "Folder: batch") }
        let second = store.addBatch(secondClips, mergeTag: "second-pass", bumpExisting: false, playSound: false)
        XCTAssertEqual(second.added, 0)
        XCTAssertEqual(second.deduplicated, 30)
        XCTAssertEqual(second.updated, 30)
        XCTAssertEqual(store.items.count, 30)
        XCTAssertTrue(store.items.allSatisfy { $0.userTags.contains("batch") && $0.userTags.contains("second-pass") })

        // Multi-file recopy bumps copied files to the top in exact copy order.
        let recopy = [
            FolderLoader.makeFileClip(path: paths[29], sourceApp: "Finder"),
            FolderLoader.makeFileClip(path: paths[28], sourceApp: "Finder"),
        ]
        let bumped = store.addBatch(recopy, mergeTag: nil, bumpExisting: true, playSound: false)
        XCTAssertEqual(bumped.added, 0)
        XCTAssertEqual(bumped.deduplicated, 2)
        XCTAssertEqual(store.items[0].filePath, paths[29])
        XCTAssertEqual(store.items[1].filePath, paths[28])
        XCTAssertTrue(store.items[0].userTags.contains("batch"))
    }
}
