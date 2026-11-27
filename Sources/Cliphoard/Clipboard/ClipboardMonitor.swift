import AppKit
import CryptoKit
import Combine
import ImageIO
import UniformTypeIdentifiers

/// The minimal set of pasteboard reads `capture()` performs. `NSPasteboard`
/// satisfies this as-is; tests provide a fake so capture can run headless
/// without touching the system pasteboard. Production behaviour is unchanged —
/// `poll()` still hands `NSPasteboard.general` straight through.
@MainActor
protocol PasteboardReading: AnyObject {
    func readObjects(forClasses classes: [AnyClass], options: [NSPasteboard.ReadingOptionKey: Any]?) -> [Any]?
    func canReadObject(forClasses classes: [AnyClass], options: [NSPasteboard.ReadingOptionKey: Any]?) -> Bool
    func string(forType type: NSPasteboard.PasteboardType) -> String?
    func data(forType type: NSPasteboard.PasteboardType) -> Data?
    /// The image on the pasteboard, if any. On `NSPasteboard` this is
    /// `NSImage(pasteboard:)`; a fake returns a directly-supplied image.
    func readImage() -> NSImage?
}

extension NSPasteboard: PasteboardReading {
    func readImage() -> NSImage? { NSImage(pasteboard: self) }
}

/// Polls `NSPasteboard.general` and turns new contents into `ClipItem`s.
@MainActor
final class ClipboardMonitor {
    private let store: ClipStore
    private let pasteboard: NSPasteboard
    private let captureState: CaptureState
    private var captureObservation: AnyCancellable?
    private(set) var captureGeneration = 0
    private var timer: Timer?
    private var activity: NSObjectProtocol?
    private var lastChangeCount: Int
    /// When we write to the pasteboard ourselves (on paste) we bump this so the
    /// next poll doesn't re-capture our own write.
    private var ignoreChangeCount: Int = -1
    /// A screenshot awaiting its web-safe rewrite, and the changeCount it was captured at.
    ///
    /// The rewrite is DEFERRED one poll tick rather than done in the capture tick, because
    /// `changeCount` can increment before the writing app has finished publishing its
    /// representations: debug.log line 1817 recorded `types=[]` at the top of `poll()` while
    /// `capture()` found an image microseconds later in the SAME tick. Clearing into that
    /// window would destroy representations that had not been written yet. Waiting a full
    /// interval and requiring the count to be unmoved means we only ever rewrite a board
    /// that has settled.
    private var pendingWebSafe: (changeCount: Int, image: NSImage)?

    init(store: ClipStore, pasteboard: NSPasteboard? = nil,
         captureState: CaptureState? = nil) {
        let pasteboard = pasteboard ?? .general
        let captureState = captureState ?? .shared
        self.store = store
        self.pasteboard = pasteboard
        self.captureState = captureState
        self.lastChangeCount = pasteboard.changeCount
        captureObservation = captureState.$isPaused.dropFirst().sink { [weak self] _ in
            guard let self else { return }
            // Reset at both boundaries, even if pause/resume happens between timer
            // ticks. A copy made during the pause must never be imported later.
            self.lastChangeCount = self.pasteboard.changeCount
            self.pendingWebSafe = nil
            self.captureGeneration += 1
        }
    }

    func start() {
        guard timer == nil else { return }
        // Opt out of App Nap. Without this, macOS suspends a backgrounded
        // accessory app that looks idle and the poll timer stops firing —
        // so new copies are only picked up after a restart. `…AllowingIdleSystemSleep`
        // keeps us awake to poll while still letting the Mac sleep normally.
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .suddenTerminationDisabled],
            reason: "Monitoring the clipboard for new copies")

        let t = Timer(timeInterval: 0.4, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.poll() }
        }
        t.tolerance = 0.1
        // `.common` modes keep polling alive during menu tracking, live
        // scrolling, and window resize — otherwise a `.default`-mode timer
        // silently pauses and clips copied in those moments are missed.
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        captureGeneration += 1
        pendingWebSafe = nil
        timer?.invalidate(); timer = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity); self.activity = nil }
    }

    /// Mark the pasteboard's CURRENT state as our own write, so `poll()` does not
    /// re-capture it.
    ///
    /// Call this AFTER writing, never before. It used to be `suppressNextChange()` and
    /// predicted the post-write value (`changeCount + 1`) from the call site, which was
    /// wrong twice over:
    ///
    ///   * Both callers armed it BEFORE the write, so when the write failed the pasteboard
    ///     never changed and the prediction stayed live — to be matched by the user's NEXT
    ///     real copy, which `poll()` then discarded as "our own paste". A failed paste
    ///     silently swallowed the following clip.
    ///   * A prediction is only correct if exactly one change lands. Reading the value the
    ///     write actually produced cannot drift, whatever the pasteboard did.
    /// Uses the same pasteboard as polling, including an isolated board in tests.
    func suppressOwnWrite() {
        ignoreChangeCount = pasteboard.changeCount
    }


    /// The cheap, main-actor half of the web-safe rewrite. Split from the render so the
    /// expensive encode never blocks the UI.
    func applyWebSafe(png: Data, expecting: Int, generation: Int) {
        guard !captureState.isPaused, Self.captureSuspensions == 0,
              generation == captureGeneration else { return }
        let pb = pasteboard
        switch WebPaste.makeWebSafe(pb, png: png, expecting: expecting) {
        case .rewritten(let newCount):
            DebugLog.write("  → added public.png for web apps "
                           + "(types now [\((pb.types ?? []).map(\.rawValue).joined(separator: ","))])")
            lastChangeCount = newCount
            ignoreChangeCount = newCount
            return
        case .restored(let restoredCount):
            // The restore bumped the real changeCount. Recording it matters: without
            // it, `guard count != lastChangeCount` below sees equality and returns
            // without updating, so the NEXT tick treats the restored board as new
            // content and captures a duplicate clip.
            lastChangeCount = restoredCount
            ignoreChangeCount = restoredCount
            DebugLog.write("  → web-safe rewrite failed; pasteboard restored")
            return
        case .lost:
            lastChangeCount = pb.changeCount
            ignoreChangeCount = pb.changeCount
            NSLog("Cliphoard: web-safe rewrite failed AND restore failed — "
                  + "the clipboard may be empty")
            DebugLog.write("  → web-safe rewrite LOST the pasteboard")
            return
        case .movedOn:
            DebugLog.write("  → web-safe rewrite abandoned (a new copy arrived)")
        case .notNeeded, .unsalvageable:
            break
        }
    }

    /// How many callers are currently asking capture to stand down.
    ///
    /// A COUNTER rather than a Bool: two overlapping sheets must not have the first one to
    /// finish re-arm capture underneath the second. Used by the archive passphrase sheets —
    /// this is a clipboard manager, and a passphrase pasted in from a password manager must
    /// not be captured into the very history that passphrase protects.
    private(set) static var captureSuspensions = 0

    static func suspendCapture() { captureSuspensions += 1 }
    static func resumeCapture() { captureSuspensions = max(0, captureSuspensions - 1) }

    /// Run `body` with capture suspended, re-arming on every path.
    @discardableResult
    static func withCaptureSuspended<T>(_ body: () -> T) -> T {
        suspendCapture()
        defer { resumeCapture() }
        return body()
    }

    func poll() {
        let pb = pasteboard
        let count = pb.changeCount

        // Suspended: swallow whatever appeared, rather than queue it for the moment the
        // sheet closes. A passphrase that reaches the history one tick late is still in
        // the history.
        if captureState.isPaused || Self.captureSuspensions > 0 {
            lastChangeCount = count
            pendingWebSafe = nil
            return
        }

        // Deliberately BEFORE the no-change guard: a settled board is exactly the case where
        // nothing has moved since the capture tick.
        if let pending = pendingWebSafe {
            pendingWebSafe = nil
            // Re-check the setting, not just the changeCount. The queue is filled under the
            // gate, but a user can turn the feature off in the interval between the capture
            // tick and this one — and a consent withdrawn a moment ago is still withdrawn.
            // Without this, flipping the toggle off within a poll tick still let one rewrite
            // through, which is the wrong failure direction for a privacy control.
            if WebPaste.isEnabled, pending.changeCount == count {
                // Render OFF the main actor. It is superlinear — 51ms at 1200x800, 268ms at
                // 2880x1800, 1200ms at 6016x3384 — so doing it inline froze the UI for about
                // a second on every full-screen grab on a 5K/6K display. The pasteboard work
                // that follows is cheap, and re-checks `count` immediately before clearing,
                // so the longer gap is safe: a board that moved meanwhile is left alone.
                let generation = captureGeneration
                Task { @MainActor [weak self] in
                    guard let png = await WebPaste.renderWebSafePNG(from: pending.image) else { return }
                    // The render can take ~1.2s on a 6K grab; an OFF flipped during it is
                    // still a withdrawal. Read live, never cached.
                    guard WebPaste.isEnabled else { return }
                    self?.applyWebSafe(png: png, expecting: count, generation: generation)
                }
                return
            }
        }

        guard count != lastChangeCount else { return }
        lastChangeCount = count

        if DebugLog.enabled {
            let typeList = (pb.types ?? []).map { $0.rawValue }.joined(separator: ",")
            DebugLog.write("change #\(count) types=[\(typeList)]")
        }

        if count == ignoreChangeCount {
            DebugLog.write("  → skipped (our own paste)")
            return
        }

        // Respect apps that mark content as transient/concealed/auto-generated
        // (e.g. password managers) and any bundle IDs the user has excluded.
        let frontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let types = (pb.types ?? []).map { $0.rawValue }
        let excluded = UserDefaults.standard.stringArray(forKey: "excludedBundleIDs") ?? []
        if Self.shouldSkip(frontmostBundleID: frontmostBundleID, types: types, excluded: excluded) {
            DebugLog.write("  → skipped (excluded app or private pasteboard)")
            return
        }

        let items = captureAll(from: pb)
        guard !items.isEmpty else {
            DebugLog.write("  → skipped (no readable content)")
            return
        }
        let sourceName = NSWorkspace.shared.frontmostApplication?.localizedName
        for item in items { item.sourceApp = sourceName }
        if items.count == 1, let item = items.first {
            DebugLog.write("  → captured \(item.kind.rawValue)")
            // A screenshot arrives with `public.heic` alone on pasteboard item 0, which WebKit
            // will not expose to JavaScript — so pasting into a Safari Web App (Messenger) does
            // nothing. Queue a web-safe rewrite for the next settled tick. See WebPaste.
            // Checked FIRST so a user who has turned it off pays nothing — not the type scan, not
            // the image read. On by default from 1.0.0; see WebPaste.isEnabled for the trade.
            if WebPaste.isEnabled,
               item.kind == .image,
               WebPaste.needsWebSafeCopy(types: types),
               let image = pb.readImage() {
                pendingWebSafe = (changeCount: count, image: image)
            }
            store.add(item)
        } else {
            DebugLog.write("  → captured \(items.count) files")
            store.addBatch(items, mergeTag: nil, bumpExisting: true, playSound: true)
        }
    }

    /// Pure decision for whether a poll should drop the current pasteboard
    /// contents without capturing. Skips when the frontmost app is on the
    /// user denylist, or when the pasteboard declares a private/auto-generated
    /// type (transient, concealed, or auto-generated).
    nonisolated static func shouldSkip(frontmostBundleID: String?, types: [String], excluded: [String]) -> Bool {
        if let id = frontmostBundleID,
           excluded.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) { return true }
        let privateTypes: Set<String> = [
            "org.nspasteboard.TransientType",
            "org.nspasteboard.ConcealedType",
            "org.nspasteboard.AutoGeneratedType",
        ]
        return types.contains(where: privateTypes.contains)
    }

    /// Turn the current pasteboard contents into one or more `ClipItem`s, prioritising
    /// file > image > text. Multi-file copies become individual `.file` clips when
    /// `splitMultiFile` is `true`, or one grouped `.file` clip when `false`.
    func captureAll(from pb: PasteboardReading,
                    splitMultiFile: Bool = FolderLoader.splitMultiFileCopies) -> [ClipItem] {
        // 1. Files take priority — drag/copy of Finder items.
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] {
            var seen: Set<String> = []
            var paths: [String] = []
            for url in urls where url.isFileURL {
                let path = url.path
                guard !path.isEmpty, seen.insert(path).inserted else { continue }
                paths.append(path)
                if paths.count >= FolderLoader.maxCopiedFiles { break }
            }
            if !paths.isEmpty {
                if splitMultiFile && paths.count > 1 {
                    return paths.map { FolderLoader.makeFileClip(path: $0, sourceApp: nil) }
                }
                if let grouped = FolderLoader.makeGroupedFileClip(paths: paths, sourceApp: nil) {
                    return [grouped]
                }
            }
        }

        // 2. Images.
        if let image = pb.readImage(), pb.canReadObject(forClasses: [NSImage.self], options: nil) {
            let item = ClipItem(kind: .image, text: "Image \(Int(image.size.width))×\(Int(image.size.height))")
            // If we can't persist the image, the clip would be unpastable — drop it.
            guard let persisted = persistImage(image) else { return [] }
            item.payloadFile = persisted.file
            item.imageHash = persisted.hash
            return [item]
        }

        // 3. Text (and styled text).
        if let string = pb.string(forType: .string), !string.isEmpty {
            let kind: ClipKind = Self.detectKind(for: string)
            let item = ClipItem(kind: kind, text: string)
            if kind == .color { item.colorHex = string.trimmingCharacters(in: .whitespaces) }
            if let rtf = pb.data(forType: .rtf) { item.rtf = rtf }
            return [item]
        }

        return []
    }

    /// Turn the current pasteboard contents into a single `ClipItem`, prioritising
    /// file > image > text. Parameterised over `PasteboardReading` so tests can
    /// exercise it against a fake; production `poll()` uses `captureAll(from:)`.
    func capture(from pb: PasteboardReading) -> ClipItem? {
        captureAll(from: pb, splitMultiFile: false).first
    }

    /// Persist the image as a SEALED (`enc1:`-marked AES-GCM) PNG named
    /// deterministically from the SHA-256 of its PLAINTEXT bytes (`<hash>.png`),
    /// returning the relative filename and the hex hash. The hash is taken over
    /// the plaintext png BEFORE sealing, so T2's content-addressed dedup is
    /// unchanged by encryption. When a payload for that hash already exists it is
    /// reused as-is. Returns `nil` on encode/seal/write failure.
    private func persistImage(_ image: NSImage) -> (file: String, hash: String)? {
        guard let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        // Hash the PLAINTEXT png; encryption layers on top of this seam (hash,
        // THEN seal) so dedup is identical to the pre-encryption build.
        let hash = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
        let name = "\(hash).png"
        let url = store.storeDirectory.appendingPathComponent(name)
        // Reuse an existing payload for this content rather than rewriting it.
        if FileManager.default.fileExists(atPath: url.path) { return (name, hash) }
        // Encrypt at rest: seal the PNG bytes so the on-disk file starts with the
        // `enc1:` marker, not PNG magic. Read sites (Paster / ClipCardView /
        // ContentView preview) decrypt via Crypto.open.
        guard let sealed = Crypto.seal(png), Crypto.isSealed(sealed) else { return nil }
        // Atomic write (temp-then-rename): an interrupted capture can never leave a
        // torn payload that is neither valid PNG nor a complete `enc1:` ciphertext.
        do { try sealed.write(to: url, options: .atomic) } catch { return nil }
        // Owner-only (0600): even sealed, these payloads (possibly screenshots of
        // password vaults / 2FA) must not be group/other-readable.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
        // Best-effort: also write a downsampled thumbnail next to the original so
        // the SwiftUI card body decodes a small image instead of the full-res PNG
        // on every re-evaluation (audit BL-09/H8). The full-res PNG above is kept
        // for paste; if thumbnailing fails we simply skip it and the card falls
        // back to the original. Thumbnail stem matches the payload so
        // cachedImage's `<stem>-thumb.png` convention still resolves.
        Self.writeThumbnail(from: png, to: store.storeDirectory.appendingPathComponent("\(hash)-thumb.png"))
        return (name, hash)
    }

    /// Downsample `pngData` to a thumbnail no larger than `maxPixelSize` on its
    /// longest edge, SEAL it (`enc1:` marker), and write the ciphertext to `url`.
    /// Best-effort: any failure is silently ignored.
    static func writeThumbnail(from pngData: Data, to url: URL, maxPixelSize: Int = 512) {
        guard let source = CGImageSourceCreateWithData(pngData as CFData, nil) else { return }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        // Render the thumbnail into in-memory PNG bytes first so we can seal it
        // before it hits disk (a URL-based destination would write plaintext).
        let buffer = NSMutableData()
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let dest = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil)
        else { return }
        CGImageDestinationAddImage(dest, thumb, nil)
        guard CGImageDestinationFinalize(dest),
              let sealed = Crypto.seal(buffer as Data), Crypto.isSealed(sealed),
              (try? sealed.write(to: url, options: .atomic)) != nil else { return }
        // Owner-only (0600): the thumbnail is an (encrypted) derivative of the clip.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func detectKind(for string: String) -> ClipKind {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        if isColor(trimmed) { return .color }
        if isLink(trimmed) { return .link }
        return .text
    }

    private static func isColor(_ s: String) -> Bool {
        // With a `#` it's unambiguously a colour.
        if s.range(of: "^#([0-9A-Fa-f]{3}|[0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$", options: .regularExpression) != nil {
            return true
        }
        // Bare hex only if 6/8 chars AND it contains a digit — otherwise letter-only
        // words that happen to be valid hex ("decade", "facade", "deadbeef") would
        // wrongly classify as colours.
        if s.range(of: "^([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$", options: .regularExpression) != nil {
            return s.rangeOfCharacter(from: .decimalDigits) != nil
        }
        return false
    }

    /// True when the whole string is a single link/email. Uses `NSDataDetector`
    /// so bare domains (`github.com`, `www.apple.com`) and emails count, while a
    /// note that merely *contains* a link stays text.
    private static func isLink(_ s: String) -> Bool {
        guard !s.isEmpty, s.count < 2048 else { return false }
        if s.lowercased().hasPrefix("mailto:") { return true }
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else {
            return false
        }
        let range = NSRange(s.startIndex..<s.endIndex, in: s)
        guard let match = detector.firstMatch(in: s, options: [], range: range), match.range.location == 0 else {
            return false
        }
        // Must span essentially the entire string (tolerate one trailing char).
        return match.range.length >= range.length - 1
    }
}
