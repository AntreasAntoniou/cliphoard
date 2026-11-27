import AppKit
import Combine

/// Owns the clipboard history. Durable storage is a SQLite database with
/// incremental row writes (no whole-file rewrites); `items` is the in-memory
/// projection that drives the reactive UI and in-memory search.
@MainActor
final class ClipStore: ObservableObject {
    private var agentNoteHistoryRevision: UInt64 = 0
    @Published private(set) var items: [ClipItem] = [] {
        didSet { agentNoteHistoryRevision &+= 1 }
    }
    /// The id of the clip most recently added or bumped — lets the bar scroll to
    /// reveal it wherever it lands in the (pinned-first) order.
    @Published private(set) var lastAddedID: UUID?

    /// Inverted index tag-id → entries, for O(1) "tag search" retrieval without
    /// any query-time embedding or per-item dot products.
    private(set) var tagIndex: [Int: [ClipItem]] = [:]
    /// Normalized user-tag → entries. Kept separate from model tag ids because
    /// these labels survive basket and model changes.
    private(set) var userTagIndex: [String: [ClipItem]] = [:]

    /// True when the app could not read its own existing data at launch.
    ///
    /// In safe mode NO migration, re-seal, re-index or bulk rewrite runs — the
    /// history is frozen exactly as found. Adding new clips stays allowed (it is
    /// purely additive and cannot harm existing rows), so the app remains usable
    /// while the user decides what to do. The UI surfaces this; failing silently
    /// is what let a key-loss event compound into permanent damage.
    @Published private(set) var safeMode = false

    /// How many stored clips could not be decrypted at launch. Shown to the user
    /// alongside `safeMode` so the message is specific rather than alarming.
    @Published private(set) var unreadableClipCount = 0

    /// Clips captured this session that were NOT written to disk, because the store was
    /// frozen. Exact rather than approximate: `safeMode` is assigned once in `init` and
    /// never cleared, `trim` returns early while frozen, and `delete`/`clearUnpinned`
    /// refuse — so nothing can remove a counted clip behind the counter's back.
    ///
    /// It exists because the refusal below is silent by design (a `DebugLog` line), and a
    /// quit path that does not say "these N go away now" is how a safety feature becomes
    /// the loss it was built to prevent.
    @Published private(set) var unsavedClipCount = 0

    /// Whether `items` is the COMPLETE stored history rather than a partial or failed
    /// read.
    ///
    /// Kept separate from `Crypto.decryptionHealthy` because they fail for unrelated
    /// reasons and the banner has to say which: the canary is about the KEY (can this
    /// process read what it wrote), this is about the DATABASE (did it read all of it).
    /// A healthy canary says nothing whatever about sqlite, which is precisely why safe
    /// mode could not see a failed load.
    @Published private(set) var storageComplete = true

    /// Proof the launch load was complete, or nil. Only `Database.loadAllStatus` can
    /// mint one, and only the destructive passes consume it.
    private var historyProof: Database.CompleteHistory?

    /// Live progress of a background (re)indexing pass, or nil when idle.
    @Published private(set) var indexing: IndexingProgress?

    struct IndexingProgress {
        var done: Int
        var total: Int
        /// Estimated seconds remaining (from the observed per-item rate).
        var etaSeconds: Double?
        var fraction: Double { total > 0 ? Double(done) / Double(total) : 0 }
    }

    /// What this install is entitled to. Held as a VALUE, read from `Licence.current` at the
    /// boundary (here, and again when Settings accepts or removes a key) rather than at each
    /// use — the `HistoryReaper` idiom, and the reason the gates below can be tested without
    /// a signed key. `@Published` so pasting a key lights Pro up with no relaunch.
    @Published var entitlement: Entitlement = Licence.current {
        didSet {
            guard entitlement != oldValue else { return }
            // The towers were loaded (or withheld) under the OLD entitlement; drop the memo
            // so the next read re-decides. Without this, buying Pro leaves image search dead
            // until the next launch — and the whole point of an offline key is that it works
            // the moment it is pasted.
            invalidatePhotoTags()
            clipEmbedderLoadedForPro = nil
            clipEmbedderMemo = nil
            clipTextBridge?.cancel(); clipTextBridge = nil
            clipLocalLoadTask?.cancel(); clipLocalLoadTask = nil; clipLocalLoadTicket = UUID()
            referenceImageTask?.cancel(); referenceImageTask = nil
            referenceImageTicket = UUID()
            referenceImageInput = nil; referenceImageVector = []
            if !entitlement.isPro { restorationAdmitted = false; searchModelsRestoring = false; startupRestorationTicket = UUID(); startupRestorationTask?.cancel() }
            if startupRestorationEnabled { restoreSearchModelsAtStartup() }
        }
    }

#if CLIPHOARD_DEVICE_LICENSING_PROTOTYPE && !APP_STORE
    private var approvedDeviceReceipt: DeviceLicenceReceipt?
    private(set) var deviceLicenceRuntime: DeviceLicenceDirectRuntime?
    /// Explicit app injection. Default construction never creates a runtime or
    /// reads Keychain, device identity, receipt storage or the network.
    func startDeviceLicensing(_ runtime: DeviceLicenceDirectRuntime) {
        guard deviceLicenceRuntime == nil else { return }
        deviceLicenceRuntime = runtime
        runtime.start { [weak self] receipt in
            guard let self else { return }
            self.approvedDeviceReceipt = receipt
            self.refreshDirectEntitlement()
        }
    }
    func refreshDirectEntitlement() {
        entitlement = DeviceLicenceDirectEntitlements.resolve(legacy: Licence.current, receipt: approvedDeviceReceipt)
    }
#endif

    // MARK: The history limit on the import path

    /// What an import does about the history limit, decided ONCE by a pure function and read
    /// by the preview box, the command line and `ingestImported` itself — so the sentence the
    /// user reads is computed from the same numbers as the rows that land.
    ///
    /// An import never LOWERS the limit: the setter runs `trim()` as it writes, and the import
    /// consults the limit before its own rows exist, so any lowering deletes the user's own
    /// clips first. The one change it may make is the one the user asked for — the lift — and
    /// the lift turns the limit OFF (0), which trims nothing.
    ///
    /// Nothing lands that the next capture would evict: `trim()` deletes rows AND unlinks their
    /// payload files. When the lift is declined, every pinned clip lands (pinned never counts);
    /// of the unpinned, the newest by `lastUsedAt` — trim's own order — land up to `room`; the
    /// rest stay in the file, which is never modified. Fewer clips arriving is a deferral; rows
    /// disappearing is a loss. Only one of those is allowed.
    struct ImportPlan: Equatable {
        let limitBefore: Int
        let unpinnedHere: Int
        /// The limit is turned off first. True only when asked AND the limit is on.
        let lifts: Bool

        var limitAfter: Int { lifts ? 0 : limitBefore }
        /// nil = no cap. Otherwise how many more unpinned clips may land.
        var room: Int? { limitAfter > 0 ? max(0, limitAfter - unpinnedHere) : nil }
        func fits(_ incomingUnpinned: Int) -> Bool { room.map { incomingUnpinned <= $0 } ?? true }

        private var neverDeleted: String {
            "The rest stay in the file — nothing is deleted from it, and nothing already here "
            + "is deleted. Pinned clips in the file are always kept."
        }

        /// BEFORE the commit — the preview box and the command line. `incomingUnpinned` is the
        /// file's own count, an upper bound. Nil when nothing about the limit needs saying.
        func preview(incomingUnpinned: Int) -> String? {
            if lifts {
                return "Your history limit (now \(limitBefore)) will first be turned off. "
                    + "Every clip in this file that isn't already here will be kept."
            }
            guard let room, incomingUnpinned > room else { return nil }
            let holds = "Your history holds \(unpinnedHere) unpinned "
                + "clip\(unpinnedHere == 1 ? "" : "s") now and keeps up to \(limitBefore), "
            if room == 0 {
                return holds + "so there is no room for more: only the pinned clips "
                    + "in this file will be kept. " + neverDeleted
            }
            return holds + "so there is room for \(room) more: the newest clips in "
                + "this file that aren't already here will be kept, up to \(room). " + neverDeleted
        }

        /// AFTER the commit — exact. Nil when nothing about the limit needs saying.
        func outcome(admittedUnpinned: Int, leftInFile: Int) -> String? {
            if lifts { return "Your history limit was \(limitBefore) and is now Unlimited." }
            guard leftInFile > 0 else { return nil }
            let kept = admittedUnpinned == 0
                ? "so there was no room for more: only the pinned clips in the file were kept, and "
                : "so the newest \(admittedUnpinned) from the file were kept, and "
            return "Your history keeps up to \(limitBefore) unpinned clips, " + kept
                + "\(leftInFile) stay in the file, which still holds all of them. Nothing "
                + "already here was deleted."
        }

        /// The command line's refusal when not everything fits and no flag was given.
        func refusal(incomingUnpinned: Int) -> String {
            "REFUSING: not all of this file fits. "
            + (preview(incomingUnpinned: incomingUnpinned) ?? "")
            + " Re-run with --accept-trim to keep the newest clips that fit (the file keeps "
            + "all of them; nothing already here is deleted), or with --set-unlimited to turn "
            + "the limit off."
        }
    }

    nonisolated static func importPlan(limitBefore: Int, unpinnedHere: Int,
                                       lift: Bool) -> ImportPlan {
        ImportPlan(limitBefore: limitBefore, unpinnedHere: unpinnedHere,
                   lifts: lift && limitBefore > 0)
    }

    /// Maximum number of unpinned items kept (0 = unlimited). Pinned items are always kept
    /// regardless. Every value is everyone's — the limit is not part of the paid split — and
    /// nothing rewrites it on a licence change, so gaining or losing Pro never trims a clip.
    /// Writing it trims at once: lowering it is a deletion the user chose; the only other
    /// writer is an import's lift, which writes 0.
    var historyLimit: Int {
        get { UserDefaults.standard.object(forKey: "historyLimit") as? Int ?? 200 }
        set { UserDefaults.standard.set(newValue, forKey: "historyLimit"); trim() }
    }

    private let dir: URL
    private let db: Database?
    let sensitiveReveal: SensitiveClipReveal
    lazy var mediaSearch = MediaSearchController(store: self)
    lazy var contentAnalysis = ContentAnalysisController(store: self)

    /// The in-flight background indexing pass, if any. A new pass cancels the
    /// previous one so overlapping model/basket changes don't run two passes
    /// that fight over the published `indexing` state.
    private var indexingTask: Task<Void, Never>?
    private var tagRebuildTask: Task<Void, Never>?
    private var tagRebuildGeneration = 0
    private var readyTagSpace: String?
    private var indexingGeneration = 0
    private var indexingSignature: String?

    /// Whether a store must freeze, as a pure function of the four facts that decide it.
    ///
    /// Extracted so each term can be asserted with the others held healthy. Asserting
    /// `store.safeMode` cannot do that: on any machine whose keychain is unreachable the
    /// canary term is unconditionally true, so every end-to-end assertion is satisfied by
    /// that term alone — deleting the sqlite term entirely survived the whole suite, which
    /// is how it was found. Same reason `HistoryReaper`'s refusals are pure functions: a
    /// rule that can only be exercised in its safe state is not a tested rule.
    static func shouldFreeze(storageComplete: Bool, decryptionHealthy: Bool,
                             itemCount: Int, unreadableCount: Int) -> Bool {
        !storageComplete
            || !decryptionHealthy
            || (itemCount >= 10 && unreadableCount * 2 > itemCount)
    }

    /// - Parameter directory: storage location. Defaults to
    ///   `~/Library/Application Support/Ditto`; tests inject a temp directory.
    init(directory: URL? = nil, sensitiveReveal: SensitiveClipReveal? = nil) {
        self.sensitiveReveal = sensitiveReveal ?? .shared
        let base = directory ?? FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Ditto", isDirectory: true)
        dir = base
        // Owner-only (0700): on a shared/multi-user Mac the store holds plaintext
        // image clips and the SQLite DB, which must not be group/other-readable.
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        // Defensively tighten an already-existing dir (created before this change
        // or with a looser umask). Best-effort.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o700], ofItemAtPath: dir.path)
        let dbPath = dir.appendingPathComponent("ditto.sqlite").path
        db = Database(path: dbPath)
        // Owner-only (0600) for the DB file itself, best-effort.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: dbPath)
        // CANARY FIRST, before anything can rewrite a row. If this process cannot
        // decrypt what a previous run wrote, every migration below is capable of
        // re-sealing unreadable bytes and making the damage permanent — which is
        // exactly how 202 clips were lost. Safe mode freezes history instead.
        Crypto.verifyCanary()
        migrateLegacyJSONIfNeeded()
        // A load that FAILED and a store that is EMPTY are different facts, and the
        // whole of this file's history is what happens when they share a value. Assigned
        // BEFORE the safe-mode early return below, deliberately: on a machine where the
        // keychain is unreachable every store is frozen and returns early, so a fact
        // recorded after that point could never be asserted by a test there.
        let load = db?.loadAllStatus() ?? .unavailable(.noDatabase)
        var proof: Database.CompleteHistory?
        if case .complete(let rows, let token) = load { items = rows; proof = token }
        historyProof = proof
        storageComplete = load.isComplete
        // repairKinds MOVED below the safe-mode decision. It deletes rows, and it ran
        // here — before safeMode was even assigned — so a frozen store could still lose
        // data to it. It also recomputes each clip's kind from `item.text`, which is
        // CIPHERTEXT when unreadable, so it would permanently mislabel history it could
        // not read.
        // Second, independent check: even with a healthy canary, if a large share
        // of existing rows will not open, something is wrong that the canary did
        // not model. Refuse to run migrations rather than guess.
        let unreadable = items.filter { Crypto.isSealed($0.text) }.count
        unreadableClipCount = unreadable
        // An unhealthy canary freezes the store, FULL STOP — no "unless the rows look
        // fine" qualifier.
        //
        // That qualifier was tried and reverted, and the reason is worth keeping. It read
        // "if every row opens, the key plainly works here", which sounds reasonable and is
        // false in the one case that matters: a store with nothing sealed yet. A fresh
        // install, or one upgrading from before at-rest encryption, has ZERO unreadable
        // rows — not because the key works, but because there is nothing to test it
        // against. Absence of evidence, read as evidence of health. Safe mode would then
        // stand down and `encryptExistingRowsIfNeeded` would seal every row under an
        // ephemeral key that dies with the process: total, permanent loss.
        //
        // It was also introduced to turn a red suite green, which is the wrong reason to
        // widen a safety gate. The right fix for a degraded test environment is a skip
        // that names the condition, not a weaker production rule.
        //
        // The ratio gate stays independent, for the converse the canary cannot model:
        // the canary opens but the rows do not.
        //
        // The third term is the sqlite analogue of the first. `safeMode` used to be
        // computed entirely from `items`, so a load that returned nothing because it
        // FAILED produced `items.count == 0`, which fails `>= 10`, which left safe mode
        // off — the freeze was structurally blind to the failure it most needed to see.
        safeMode = Self.shouldFreeze(storageComplete: storageComplete,
                                     decryptionHealthy: Crypto.decryptionHealthy,
                                     itemCount: items.count,
                                     unreadableCount: unreadable)
        if safeMode {
            let reason: String
            if case .unavailable(let why) = load {
                // NOT "\(unreadable)/\(items.count) clips are unreadable" — both are
                // zero here, so that phrasing renders as "can't read 0 of 0 clips".
                reason = "the stored history could not be read in full (\(why)). An "
                       + "empty or short read is NOT an empty history"
            } else if !Crypto.decryptionHealthy {
                reason = "the startup canary did not open — this process cannot read what a "
                       + "previous run wrote"
            } else {
                reason = "\(unreadable)/\(items.count) clips are unreadable"
            }
            NSLog("Cliphoard: SAFE MODE — \(reason). No migration, re-seal or re-index "
                  + "will run; nothing will be deleted.")
            DebugLog.write("SAFE MODE — \(reason)")
            sortStable()
            rebuildTagIndex()
            rebuildUserTagIndex()
            return
        }
        // Ordered BEFORE the index builds below: a clip that turns out to be a
        // secret must have its vectors dropped before anything can put it back
        // into a tag bucket.
        backfillDetectorFlagsIfNeeded()
        encryptExistingRowsIfNeeded()
        reKeyToSecureEnclaveIfNeeded()
        encryptSourceAppIfNeeded()
        encryptImagePayloadsIfNeeded()
        sortStable()
        rebuildTagIndex()
        rebuildUserTagIndex()
        // The destructive passes take PROOF the load was complete, not the store's word
        // for it. `proof` is non-nil only on a `.complete` read; safe mode already
        // returned above, so this is belt and braces rather than the only guard.
        if let proof {
            HistoryReaper.sweepOrphanPayloads(in: dir, history: proof)
            if let dead = HistoryReaper.orphanedImageRows(in: dir, history: proof),
               !dead.isEmpty {
                items.removeAll { dead.contains($0.id) }
                db?.delete(ids: Array(dead))
                // RE-MINT the token. It was minted by the load ABOVE, and the sweep has
                // just deleted rows out from under it — so `storedCount` now describes a
                // database that no longer exists, and `items.count == proof.storedCount`
                // is false for the rest of the process. Every consumer of that comparison
                // then refuses: the source-app migration silently declines to stamp, and
                // the export refuses outright, on a store that is in fact perfectly whole.
                // Nothing here reads the stale value today by luck of ordering, and the
                // export is the first caller that would have.
                if case .complete(let rows, let token) = db?.loadAllStatus() {
                    items = rows
                    historyProof = token
                }
            }
        }
        // Moved here from above the safe-mode decision: it deletes rows and it rewrites
        // each clip's kind from `item.text`, which is ciphertext when unreadable. Running
        // it before the freeze was decided meant a degraded launch could both delete and
        // permanently mislabel history it could not read.
        repairKinds()
        // After the safe-mode early return above, so safe mode is honoured by
        // construction here rather than by remembering a second check.
        scheduleImageUnderstanding()
        if directory == nil { contentAnalysis.schedule() }
    }

    /// One-time re-key: when the encryption key gains Secure-Enclave backing, rows
    /// sealed with the old random key (decrypted during loadAll via Crypto's legacy
    /// fallback) are re-sealed under the Enclave-derived key. No data loss even if
    /// interrupted — `Crypto.open` still falls back to the old key for any row not
    /// yet re-sealed. Gated by a flag; only runs on Secure-Enclave Macs.
    private func reKeyToSecureEnclaveIfNeeded() {
        let flag = "reKeySEv2"
        guard Crypto.usesSecureEnclave, !UserDefaults.standard.bool(forKey: flag) else { return }
        // Same rule as above: stamp only what actually landed. A re-key that wrote nothing
        // must be retried, not retired.
        // Compare against the DATABASE's own count, not the in-memory list. The row
        // loader stops on ANY non-row result, so a transient sqlite error mid-scan
        // silently yields a TRUNCATED `items` — and `written == items.count` would then
        // pass on the truncated set and retire the migration permanently, leaving the
        // unloaded rows plaintext forever.
        guard let db, let proof = historyProof, items.count == proof.storedCount else {
            DebugLog.write("migrate: no database, or the launch load was not proven "
                           + "complete — NOT stamping re-key")
            return
        }
        // Skip rows this process cannot open. `Database.insert` re-seals `item.text`, so a row
        // already holding ciphertext would be sealed AGAIN — recoverable (`open` unwraps up to
        // `maxUnsealRounds`) but it burns rounds for nothing, and re-persisting bytes we cannot
        // read is not what this migration is for.
        //
        // The tally compares against ELIGIBLE, not `items.count`. Comparing against the whole
        // list would make the guard unsatisfiable the moment a single row is unreadable, so the
        // marker would never stamp and this pass would run on every launch forever — trading a
        // double-seal for an unretirable migration.
        let eligible = items.filter { !Crypto.isSealed($0.text) }
        var written = 0
        for item in eligible where db.insert(item) { written += 1 }
        guard written == eligible.count else {
            DebugLog.write("migrate: re-key wrote \(written)/\(eligible.count) eligible rows "
                           + "(\(items.count - eligible.count) unreadable, skipped) — NOT "
                           + "stamping the marker, so a healthy launch retries")
            return
        }
        db.vacuum()
        UserDefaults.standard.set(true, forKey: flag)
    }

    /// One-time migration: rewrite every row so its content is encrypted at rest
    /// (inserts now encrypt). Rows loaded as legacy plaintext are unaffected in
    /// memory; this just re-persists them sealed. Runs once, gated by a flag.
    private func encryptExistingRowsIfNeeded() {
        let key = "dbEncryptedV1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        // Count what actually landed. The marker used to be stamped unconditionally, so a
        // pass in which EVERY insert refused — which is exactly what happens when the seal
        // is fail-closed against an ephemeral key — retired the migration permanently.
        // The rows stay unencrypted forever and no healthy launch ever revisits them.
        // A one-shot marker must record work done, not merely an attempt made.
        // A live database is required before stamping. `items` comes from `db?.loadAll()
        // ?? []`, so a FAILED sqlite open forces items empty — and zero-equals-zero then
        // passes the count check and stamps a marker for work that never happened. The
        // setting survives the failed launch, so the next healthy one loads plaintext rows
        // and never revisits them: one transient open failure permanently retires at-rest
        // encryption. This was a hole in my own counting fix, not in the original code.
        // Compare against the DATABASE's own count, not the in-memory list. The row
        // loader stops on ANY non-row result, so a transient sqlite error mid-scan
        // silently yields a TRUNCATED `items` — and `written == items.count` would then
        // pass on the truncated set and retire the migration permanently, leaving the
        // unloaded rows plaintext forever.
        guard let db, let proof = historyProof, items.count == proof.storedCount else {
            DebugLog.write("migrate: no database, or the launch load was not proven "
                           + "complete — NOT stamping encrypt-existing")
            return
        }
        // Same rule and the same tally correction as the re-key pass above: skip rows this
        // process cannot open, and compare against ELIGIBLE rather than `items.count`, or one
        // unreadable row makes the guard unsatisfiable and the migration unretirable.
        let eligible = items.filter { !Crypto.isSealed($0.text) }
        var written = 0
        for item in eligible where db.insert(item) { written += 1 }
        guard written == eligible.count else {
            DebugLog.write("migrate: encrypt-existing wrote \(written)/\(eligible.count) "
                           + "eligible rows (\(items.count - eligible.count) unreadable, "
                           + "skipped) — NOT stamping the marker, so a healthy launch retries")
            return
        }
        db.vacuum()   // purge stale plaintext from free pages
        UserDefaults.standard.set(true, forKey: key)
    }

    /// One-time migration: seal the source app on every row still carrying it in the
    /// clear. Inserts now seal it (`Database.insert`), and `loadAll` opens it either
    /// way, so this only re-persists rows written before the column was content.
    ///
    /// Selects by the COLUMN (`plaintextSourceAppIDs`), not by the loaded value: in
    /// memory a sealed name and a plaintext one read identically. Same guards as the
    /// two passes above — a proven-complete load, a scan that reached its end, a tally
    /// against ELIGIBLE — plus one transaction around the writes, so a row that fails
    /// to land rolls the whole pass back and the next launch retries from scratch
    /// rather than stamping over a half-sealed table.
    private func encryptSourceAppIfNeeded() {
        let key = "sourceAppEncryptedV1"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        guard let db, let proof = historyProof, items.count == proof.storedCount else {
            DebugLog.write("migrate: no database, or the launch load was not proven "
                           + "complete — NOT stamping source-app seal")
            return
        }
        guard let plaintext = db.plaintextSourceAppIDs() else {
            DebugLog.write("migrate: the source-app scan stopped early — NOT stamping "
                           + "source-app seal, so a healthy launch retries")
            return
        }
        let started = Date()
        let eligible = items.filter {
            plaintext.contains($0.id.uuidString) && !Crypto.isSealed($0.text)
        }
        var written = 0
        let committed = db.transaction {
            for item in eligible where db.insert(item) { written += 1 }
        }
        guard committed, written == eligible.count else {
            DebugLog.write("migrate: source-app seal wrote \(written)/\(eligible.count) "
                           + "eligible rows (committed: \(committed)) — NOT stamping the "
                           + "marker, so a healthy launch retries")
            return
        }
        db.vacuum()   // purge stale plaintext from free pages
        UserDefaults.standard.set(true, forKey: key)
        let ms = Int(Date().timeIntervalSince(started) * 1000)
        DebugLog.write("migrate: source-app sealed \(written) row(s) in \(ms) ms")
    }

    /// One-time, best-effort: seal every on-disk image payload + thumbnail that is
    /// still plaintext, so at-rest bytes carry the `enc1:` marker instead of PNG
    /// magic. New captures are already sealed by ClipboardMonitor.persistImage;
    /// this upgrades PNGs written before encryption. Non-destructive: any `*.png`
    /// already carrying the marker is skipped, so the pass is idempotent and safe
    /// to re-run if interrupted (the read path's Crypto.open still handles any
    /// not-yet-sealed file). The overwrite is atomic (write-temp-then-rename), so
    /// an interrupted/failed write can never leave a torn payload that is neither
    /// valid PNG nor a complete `enc1:` ciphertext — the original plaintext stays
    /// intact and the pass simply re-runs next launch. Filename-based, so T2's `<hash>.png` / `<hash>-thumb.png`
    /// naming and sweepOrphanPayloads/delete paths are unaffected. Gated by a flag.
    private func encryptImagePayloadsIfNeeded() {
        let flag = "imagesEncryptedV1"
        guard !UserDefaults.standard.bool(forKey: flag) else { return }

        // NEVER under an ephemeral key. This pass OVERWRITES each original PNG in place,
        // and it uses the fail-OPEN seal, which cannot be guarded the way `sealStrict`
        // is: making it refuse would return plaintext and write cleartext to disk. So the
        // gate belongs here.
        //
        // Without it, one launch with an unreachable keychain turns every image payload
        // into ciphertext under a key that dies at exit — irreversibly, because the
        // original bytes are gone — and then stamps the marker so it never retries.
        //
        // The stamp is now conditional too: a pass that did nothing must not record
        // itself as done, or a later healthy launch skips work that was never performed.
        guard !Crypto.ensureKeyResolved(), Crypto.decryptionHealthy else {
            DebugLog.write("images: NOT re-sealing payloads — key is ephemeral or "
                           + "decryption is unhealthy. Marker left unset so a healthy "
                           + "launch retries.")
            return
        }

        if let entries = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil) {
            for url in entries where url.pathExtension.lowercased() == "png" {
                guard let raw = try? Data(contentsOf: url), !Crypto.isSealed(raw),
                      let sealed = Crypto.seal(raw), Crypto.isSealed(sealed) else { continue }
                do { try sealed.write(to: url, options: .atomic) } catch { continue }
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }
        UserDefaults.standard.set(true, forKey: flag)
    }

    // MARK: Detector backfill

    /// Gate for the one-time detector backfill. The version lives in the key
    /// itself: shipping a materially better detector means adding
    /// `detectorBackfillV2` rather than redefining what an already-set flag
    /// meant, so an upgrade can re-run the pass without a schema change.
    static let detectorBackfillDefaultsKey = "detectorBackfillV1"

    /// True for a clip whose Tier-1 verdict was (as far as we can tell) never
    /// computed — it predates `ClipStore.add`'s detector pass (design §5).
    ///
    /// There is no "scanned" column to consult, so the predicate is deliberately
    /// **over-inclusive**: a scanned prose clip on which nothing fired is
    /// indistinguishable from an unscanned one, and it is re-scanned. That is the
    /// fail-closed direction — a false positive costs one sub-millisecond pure
    /// function call and produces the same empty verdict (the pass is idempotent),
    /// whereas a false negative would leave a secret unscanned, and therefore in
    /// the CoreML index, forever.
    static func needsDetectorBackfill(_ item: ClipItem) -> Bool {
        // NEVER scan a row whose text is CIPHERTEXT. `Detectors.scan` would classify base64,
        // the verdict is persisted by `db.insert`, and a false `.secret` PURGES that clip's
        // vectors and image print irreversibly. Same defect as `repairKinds`, same window —
        // this pass also runs on the first healthy launch, over the same unreadable rows,
        // which is to say the instant anyone recovers a store by clearing a poisoned canary.
        //
        // Also correct on its own terms: `flags.isEmpty && shape == nil` means "never
        // scanned", and a row this process cannot open has not been scanned and cannot be.
        // Deferring leaves it for a launch that can actually read it.
        guard !Crypto.isSealed(item.text) else { return false }
        return item.flags.isEmpty && item.shape == nil
    }

    /// One-time backfill: compute `flags` + `shape` for every clip captured
    /// before the detectors existed, persist the verdict, and — critically —
    /// PURGE the vectors of anything that turns out to be `.secret` /
    /// `.quarantined`.
    ///
    /// Why the purge is the point: `add` can veto indexing only for clips it
    /// sees at capture time. Every clip already in history was embedded before
    /// any detector existed, so a password or an API token sitting in the store
    /// today is still a live row in the CoreML index and still reachable by
    /// semantic search. Flagging it without dropping its vector would put a
    /// warning badge on a leak instead of closing it, so the purge is both
    /// in-memory (`embeddings = [:]`) and on-disk (`Database.deleteEmbeddings`),
    /// exactly as `reindexStale` does for a clip that becomes vetoed later.
    ///
    /// Runs at construction, never on the copy hot path — `add` keeps its single
    /// scan of the single clip being captured and never loops over history.
    /// Cheap: pure byte rules over clips that have no verdict yet, one batched
    /// transaction, and a row write only for the clips that actually changed.
    /// Resumable: the completion flag is set only after a whole pass, so an
    /// interrupted (crashed) run simply repeats — the scan is a pure function of
    /// the clip, so re-running it cannot produce a different answer.
    private func backfillDetectorFlagsIfNeeded() {
        let flag = Self.detectorBackfillDefaultsKey
        guard !UserDefaults.standard.bool(forKey: flag) else { return }
        let candidates = items.filter(Self.needsDetectorBackfill)
        var scanned = 0
        var purged = 0
        // Only a COMMITTED pass may mark the backfill done. Setting the one-shot
        // flag after a rolled-back transaction would retire the backfill forever
        // while the rows stayed unscanned — and these are precisely the clips
        // captured before detectors existed, so a secret already in the history
        // would keep its vector in the CoreML index with nothing left to catch it.
        var committed = true
        if !candidates.isEmpty {
            committed = db?.transaction {
                for item in candidates {
                    let verdict = Detectors.scan(text: SemanticRanker.searchText(item),
                                                 kind: item.kind, sourceApp: item.sourceApp)
                    item.flags = verdict.flags
                    item.shape = verdict.shape
                    // Same belt-and-braces as `add`: the origin rule is the one
                    // signal that must hold even if the content pass ever bails
                    // early, so OR it in explicitly rather than assume.
                    if Detectors.isSensitiveSource(item.sourceApp) { item.flags.insert(.quarantined) }
                    scanned += 1
                    let vetoed = item.isIndexVetoed
                    if vetoed {
                        item.embeddings = [:]
                        item.imageFeature = nil
                        db?.deleteEmbeddings(clipID: item.id)
                        db?.deleteImageFeature(clipID: item.id)
                        purged += 1
                    }
                    // Nothing fired and no shape: the stored row already reads
                    // back as exactly this verdict, so skip the write entirely.
                    guard vetoed || !item.flags.isEmpty || item.shape != nil else { continue }
                    db?.insert(item)
                }
            } ?? false      // no database open → nothing was persisted
        }
        guard committed else {
            DebugLog.write("detector backfill: transaction rolled back — NOT marking done, will retry")
            return
        }
        UserDefaults.standard.set(true, forKey: flag)
        if scanned > 0 {
            DebugLog.write("detector backfill: scanned \(scanned) unscanned clips, purged vectors from \(purged)")
        }
    }

    /// Re-derive each text-bearing clip's kind from deterministic detection, repairing
    /// rows a past embedding-based `refineKind` mis-promoted (e.g. plain words stored as
    /// Links). Idempotent and cheap (O(n)); runs once per launch.
    ///
    /// NON-DESTRUCTIVE — it updates metadata and nothing else. The half that DELETED
    /// image rows whose payload had "vanished" now lives in `HistoryReaper`, where it
    /// cannot run without proof the history was read whole. Two reasons it had to move:
    /// a launch that loaded nothing deleted every image row, and the vanish test itself
    /// was `FileManager.fileExists` per file, which answers false both for "not there"
    /// and for "I could not stat it".
    private func repairKinds() {
        for item in items where item.kind != .image {
            // NEVER re-derive a kind from CIPHERTEXT. For a row this process cannot open,
            // `item.text` IS the sealed `enc1:…` string, so `detectKind` classifies base64 —
            // and the answer is written to disk by `updateMeta` below.
            //
            // The timing is what makes this urgent rather than theoretical. `repairKinds` is
            // called AFTER the safe-mode early return, so it is inert while the store is
            // frozen and fires on the FIRST HEALTHY LAUNCH — which is to say, the instant
            // anyone clears a poisoned canary to recover a store. The rows it would rewrite
            // are exactly the ones already hurt, and a link or a colour silently becomes
            // `.text` with its `colorHex` dropped, permanently, destroying the metadata a
            // future key recovery was meant to restore whole.
            //
            // `updateMeta` writes only kind/last_used_at/pinned/use_count, so the ciphertext
            // itself is never at risk — this is metadata loss, and it is still irreversible.
            guard !Crypto.isSealed(item.text) else { continue }
            guard item.payloadFile == nil, item.filePath == nil else { continue }
            let correct = ClipboardMonitor.detectKind(for: item.text)
            guard correct != item.kind else { continue }
            item.kind = correct
            item.colorHex = correct == .color ? item.text.trimmingCharacters(in: .whitespaces) : nil
            db?.updateMeta(item)
        }
    }

    /// Directory where binary payloads (images) live.
    var storeDirectory: URL { dir }

    // MARK: - Image understanding

    /// Bumped on every applied result. `PanelViewModel.ResultsKey` proxies store changes
    /// by `(items.count, lastAddedID)` and its own comment admits an in-place mutation
    /// that touches neither is undetected — recognition landing is exactly that mutation,
    /// so without this the panel shows stale results until the next copy and the feature
    /// looks broken.
    private(set) var imageUnderstandingRevision = 0
    private var imageTask: Task<Void, Never>?
    @Published private(set) var imageProgress: IndexingProgress?

    /// Opt-out. Default ON: the image bytes are already sealed in this database, so
    /// recognition extracts nothing that was not already stored, and it never leaves the
    /// machine. What it changes is REACHABILITY, which is why the withhold rule below is
    /// wider than the ordinary index veto.
    static var imageUnderstandingEnabled: Bool {
        get {
            UserDefaults.standard.object(forKey: "imageUnderstandingEnabled") == nil
                ? true : UserDefaults.standard.bool(forKey: "imageUnderstandingEnabled")
        }
        // GATE 2, half one: the ambient setter REFUSES `true` for a free build, reading the
        // entitlement at this boundary. So no path through the UI — nor a `defaults write`
        // routed through here — can leave the stored preference claiming a capability this
        // build will not perform.
        set { setImageUnderstanding(newValue, entitlement: Licence.current) }
    }

    /// The gated setter, taking the entitlement as a VALUE.
    static func setImageUnderstanding(_ on: Bool, entitlement: Entitlement) {
        UserDefaults.standard.set(on && entitlement.isPro, forKey: "imageUnderstandingEnabled")
    }

    /// GATE 2, half two: what actually RUNS. The preference above defaults to ON for an
    /// untouched install, so gating only the setter would leave every fresh free install
    /// reading text out of screenshots — a Pro row, performed for free, by default. This is
    /// the predicate the recognition pass and the CLIP towers consult.
    static func imageUnderstandingAllowed(_ entitlement: Entitlement) -> Bool {
        entitlement.isPro && imageUnderstandingEnabled
    }

    /// Exactly the rows the pass has never looked at. The column IS the marker, so
    /// backfill and steady state are one code path and a crash mid-pass leaves the
    /// remainder untouched — no UserDefaults one-shot flag, which is what forced the
    /// detector backfill's predicate to be deliberately over-inclusive.
    static func needsImageUnderstanding(_ item: ClipItem) -> Bool {
        item.kind == .image && item.payloadFile != nil && item.ocrText == nil
    }

    /// The only place recognised TEXT is ever assigned. (Two other sites write the empty
    /// marker — a vetoed clip and an undecryptable payload, both in the pass below — and
    /// neither has any recognised text to leak; the load initialiser assigns what was
    /// already stored. Saying "the only assignment" would be false 70 lines down.)
    ///
    /// Synchronous from the scan to the assignment, with NO suspension between them.
    ///
    /// That is the whole safety argument, not a style preference. `flags` is mutable and
    /// this is the first thing in the codebase that mutates it after capture; if a
    /// suspension point were introduced between reading the verdict and writing the
    /// decision, the decision would be made against flags that had already moved. Do not
    /// "tidy" an await into this function.
    ///
    /// Order: scan → union → decide → assign → purge → persist → index.
    func applyImageUnderstanding(_ result: ImageUnderstanding.Result, to item: ClipItem) {
        // 1. SCAN FIRST. The recognised string is untrusted content no detector has seen:
        //    the capture-time scan ran against the placeholder caption ("Image 1920×1080")
        //    and necessarily returned nothing, because recognition cannot run on the
        //    sub-second poll path. Nothing else re-scans.
        let verdict = Detectors.scan(text: result.text, kind: item.kind, sourceApp: item.sourceApp)

        // 2. UNION, never assign. `add` assigns (`item.flags = verdict.flags`) and is
        //    safe there only because it re-ORs the origin quarantine immediately after.
        //    Copying that idiom here would clear `.quarantined` from a password-manager
        //    screenshot the instant recognition finished — a total veto bypass, in code
        //    that reads correct.
        item.flags.formUnion(verdict.flags)

        // 3. Decide BEFORE assigning. Withholding is wider than vetoing, deliberately:
        //    see ClipItem.ocrWithholdFlags.
        let withhold = item.isIndexVetoed
            || !item.flags.isDisjoint(with: ClipItem.ocrWithholdFlags)
        item.ocrText = withhold ? "" : result.text

        // 4. If the clip is NOW vetoed, drop everything derived. It was embedded at
        //    capture on its caption, and may hold a print. A perceptual print of a
        //    vault screenshot still confirms the user viewed that exact screen.
        if item.isIndexVetoed {
            item.embeddings = [:]
            item.imageFeature = nil
            db?.deleteEmbeddings(clipID: item.id)
            db?.deleteImageFeature(clipID: item.id)
        } else if !result.featurePrint.isEmpty {
            item.imageFeature = (revision: result.featurePrintRevision, vector: result.featurePrint)
            db?.upsertImageFeature(clipID: item.id, revision: result.featurePrintRevision,
                                   vector: result.featurePrint)
        }

        // 5. Persist the sealed text and the flags together.
        db?.updateOCR(item)

        if EmbedderProvider.active is GemmaTextEmbedder {
            item.embeddings[EmbedderProvider.active.signature] = nil
            reindexStale()
        }
        // 6. ONLY NOW may the model see it — and unconditionally, NOT gated on staleness:
        //    the clip was already embedded at capture on its caption, so it is not stale,
        //    and that worthless vector would never otherwise be replaced.
        if !item.isIndexVetoed && DeepSearch.level != .off {
            ClipIndexer.index(item)
            if let emb = item.embeddings[EmbedderProvider.active.signature] {
                db?.upsertEmbedding(clipID: item.id, model: EmbedderProvider.active.signature,
                                    embedding: emb)
            }
        }
        removeFromTagIndex(item)
        addToTagIndex(item)
        imageUnderstandingRevision &+= 1
        objectWillChange.send()
    }

    /// File text shares the existing sealed derived-text column. It is never pasted
    /// instead of the original file, and the same credential-withholding rules apply.
    func applyDocumentText(_ text: String, to item: ClipItem) {
        guard !safeMode, storageComplete, ContentAnalysisPreferences.documentText,
              item.kind == .file, items.contains(where: { $0 === item }) else { return }
        applyImageUnderstanding(.init(text: text, featurePrint: [], featurePrintRevision: 0), to: item)
    }

    func invalidateDocumentTextIndex() {
        guard !safeMode, storageComplete else { return }
        for item in items where item.kind == .file && item.ocrText != nil {
            item.embeddings = [:]
            db?.deleteEmbeddings(clipID: item.id)
        }
        rebuildTagIndex()
        reindexStale()
    }

    @discardableResult
    func setNSFW(_ flagged: Bool, on item: ClipItem) -> Bool {
        guard !safeMode, storageComplete, items.contains(where: { $0 === item }) else { return false }
        guard flagged != item.flags.contains(.nsfw) else { return true }
        let old = item.flags
        if flagged { item.flags.insert(.nsfw) } else { item.flags.remove(.nsfw) }
        guard db?.updateOCR(item) == true else { item.flags = old; return false }
        sensitiveReveal.classificationDidChange(for: item)
        objectWillChange.send()
        return true
    }

    /// Recognise text + prints for every never-analysed image, serialized, off the main
    /// actor, resumable.
    ///
    /// NOT on the capture path: recognition costs 100–300 ms and `ClipboardMonitor.poll`
    /// fires every 0.4 s. NOT lazy-on-first-search either — that would put a stall on the
    /// first keystroke after launch and run Vision inside a view body.
    func scheduleImageUnderstanding() {
        // Safe mode is absolute. This pass REWRITES rows that already exist, which is
        // precisely the bulk mutation safe mode exists to forbid. (Belt and braces: the
        // `init` call site already sits after the safe-mode early return, so this is
        // honoured by construction there — but `add` also schedules.)
        // Logged, because a background pass that silently does nothing is indistinguishable
        // from a broken one — and counts/reasons are not content, so this is safe to log.
        func report(_ message: String) {
            NSLog("Cliphoard images: \(message)")
            DebugLog.write("images: \(message)")
        }
        guard !safeMode else { return report("skipped — SAFE MODE") }
        guard Self.imageUnderstandingAllowed(entitlement) else {
            return report(entitlement.isPro ? "skipped — turned off in Settings"
                                            : "skipped — reading text in images is Cliphoard Pro")
        }
        guard imageTask == nil else { return }   // already running; not worth a line
        let pending = items.filter(Self.needsImageUnderstanding).count
        report("pass starting — \(pending) unanalysed of "
               + "\(items.filter { $0.kind == .image }.count) image clips")
        imageTask = Task { @MainActor [weak self] in
            defer { self?.imageTask = nil; self?.imageProgress = nil }
            // Failures are remembered for THIS LAUNCH only. A transient decrypt failure
            // must retry next launch rather than be stamped `""` — "analysed, nothing
            // there" — forever.
            var attempted: Set<UUID> = []
            while !Task.isCancelled {
                guard let self else { return }
                // EITHER product may be missing independently. Every image already in the
                // store has been through Vision but has no pixel vector, so a batch keyed
                // only on `needsImageUnderstanding` would never reach them and the feature
                // would appear to work while indexing nothing but new clips.
                let batch = self.items.filter {
                    (Self.needsImageUnderstanding($0)
                        || (self.clipEmbedder != nil && Self.needsCLIPVector($0)))
                    && !attempted.contains($0.id)
                }
                guard !batch.isEmpty else { break }   // drains clips added mid-pass
                var done = 0
                self.imageProgress = IndexingProgress(done: 0, total: batch.count)
                for item in batch {
                    if Task.isCancelled { return }
                    attempted.insert(item.id)
                    defer {
                        done += 1
                        self.imageProgress = IndexingProgress(done: done, total: batch.count)
                    }
                    // A clip already vetoed at entry is NEVER analysed. Cheapest possible
                    // protection: the pixels are not even decoded.
                    guard !item.isIndexVetoed else {
                        item.ocrText = ""            // analysed-and-nothing-stored
                        self.db?.updateOCR(item)
                        continue
                    }
                    guard let png = self.decryptedPayload(item) else {
                        // Unreadable payload. The state machine does NOT cover this for
                        // free — `Crypto.open` fails open for strings — so mark it here,
                        // explicitly, rather than leaving it to be retried forever.
                        item.ocrText = ""
                        self.db?.updateOCR(item)
                        continue
                    }
                    // Vision OFF the main actor: the panel must never stall behind it.
                    // Skipped when this clip is here only for its pixel vector — re-running
                    // recognition would rewrite `ocr_text` for no gain, and on a clip the
                    // detector deliberately withheld it could overwrite the empty marker.
                    if Self.needsImageUnderstanding(item) {
                        let analyze = ImageUnderstanding.analyze
                        let result = await Task.detached(priority: .utility) { analyze(png) }.value
                        self.applyImageUnderstanding(result, to: item)
                    }

                    // The CLIP vector rides the SAME decrypted payload, in the same loop.
                    // Not a second pass on purpose: a separate one would decrypt every
                    // image a second time and double the window in which plaintext pixels
                    // are in memory, to compute something from bytes we already hold.
                    //
                    // Off the main actor for the same reason as Vision — this is ~6x the
                    // inference of a patch16 tower, which is affordable ONLY because it is
                    // background work that happens once per image, ever. The user never
                    // waits for it; the query path is the text tower, which is untouched.
                    if let clip = self.clipEmbedder, !item.isIndexVetoed {
                        let vector = await Task.detached(priority: .utility) {
                            clip.embed(imageData: png)
                        }.value
                        self.applyCLIPVector(vector, to: item)
                    }
                    // Character COUNT and outcome only — never a character of the text.
                    // The whole point is that some of this is deliberately not stored;
                    // logging it would defeat that more thoroughly than storing it.
                    // Read back off the ITEM rather than off a result value, so this reports
                    // what was actually stored regardless of which halves of the pass ran.
                    let printDim = item.imageFeature?.vector.count ?? 0
                    let clipDim = item.embeddings[CLIPEmbedder.signature]?.vector.count ?? 0
                    DebugLog.write("images: \(done + 1)/\(batch.count) — "
                          + "\((item.ocrText ?? "").isEmpty ? "nothing stored" : "\(item.ocrText!.count) chars")"
                          + ", print \(printDim == 0 ? "none" : "\(printDim)-d")"
                          + ", clip \(clipDim == 0 ? "none" : "\(clipDim)-d")")
                    await Task.yield()
                }
            }
        }
    }

    // MARK: - Joint text/pixel search (OpenVision)

    /// Loaded once, lazily, and allowed to be nil forever. Every call site treats a missing
    /// embedder as "this feature is not available", never as an error: the app must work
    /// exactly as it did before if the towers are absent, because for most of its life they
    /// were. `load()` is all-or-nothing across both towers and the tokenizer.
    /// Memoised rather than `lazy`, because `lazy` resolves exactly once and this now
    /// depends on a value that changes while the app is running: a key pasted in Settings
    /// must load the towers without a relaunch, and a key removed must drop them.
    /// `clipEmbedderLoadedForPro` records WHICH entitlement the memo was taken under, so
    /// "loaded and absent" stays distinct from "not yet loaded".
    private var clipEmbedderMemo: CLIPEmbedder?
    private var clipEmbedderLoadedForPro: Bool?
    private var clipTextBridge: GemmaTextEmbedder?
    private var clipLocalLoadTicket = UUID()
    private var clipLocalLoadTask: Task<Void, Never>?
    private var referenceImageTicket = UUID()
    private var referenceImageTask: Task<Void, Never>?
    private var referenceImageInput: Data?
    private var referenceImageVector: [Float] = []

    private var photoTagGeneration = 0
    private var photoTagCache: [UUID: [String]] = [:]
    private var photoTagTasks: [UUID: Task<Void, Never>] = [:]
    private func invalidatePhotoTags() {
        photoTagGeneration &+= 1
        photoTagCache.removeAll()
        photoTagTasks.values.forEach { $0.cancel() }; photoTagTasks.removeAll()
    }

    private func installCLIP(_ model: CLIPEmbedder) {
        clipEmbedderMemo = model
        clipTextBridge?.cancel()
        clipTextBridge = GemmaTextEmbedder(dimension: CLIPEmbedder.dimension,
            signature: CLIPEmbedder.signature, relevanceFloor: CLIPEmbedder.relevanceFloor,
            truncate: false, compute: { [weak self] text, _ in
                let allowed = await MainActor.run {
                    guard let self else { return false }
                    return Self.imageUnderstandingAllowed(self.entitlement) && !self.safeMode
                }
                guard allowed else { return [] }
                return model.embed(text: text)
            }, changed: { [weak self] in
                Task { @MainActor in self?.objectWillChange.send() }
            })
    }

    @Published private(set) var imageModelState: EmbedderState.State = .notInstalled("OpenVision")
    @Published private(set) var imageModelPreparing = false
    /// Readiness without triggering lazy loading from a SwiftUI render.
    var imageSearchModelReady: Bool {
        clipEmbedderMemo != nil && Self.imageUnderstandingAllowed(entitlement) && !safeMode
    }
    private var imageModelTask: Task<Void, Never>?
    private var imageModelTicket = UUID()

    @Published private(set) var searchModelsRestoring = false
    private var startupRestorationEnabled = false
    func startSearchModelRestoration() {
        startupRestorationEnabled = true
        restoreSearchModelsAtStartup()
    }
    private var restorationAdmitted = false
    private var startupRestorationTask: Task<Void, Never>?
    private var startupRestorationTicket = UUID()
    func restoreSearchModelsAtStartup() {
        guard entitlement.isPro, !safeMode, storageComplete, !restorationAdmitted else { return }
        restorationAdmitted = true
        let requirements = ModelRestorationPolicy.requirements(pro: entitlement.isPro, safeMode: safeMode, storageComplete: storageComplete)
        if requirements.contains(.pictures), Self.imageUnderstandingAllowed(entitlement) {
            prepareImageSearchModel(allowDownload: false, restoring: true)
        }
        let startupTicket = UUID(); startupRestorationTicket = startupTicket
        searchModelsRestoring = true
        let pictureTask = imageModelTask
        startupRestorationTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.startupRestorationTicket == startupTicket { self.searchModelsRestoring = false; self.startupRestorationTask = nil } }
            await ModelRestorationSequence.run(allowed: {
                self.startupRestorationTicket == startupTicket && self.entitlement.isPro && !self.safeMode && self.storageComplete
            }, pictures: { await pictureTask?.value }, media: {
                self.mediaSearch.restorePreviouslySelectedModels()
                await self.mediaSearch.waitForCurrentPreparation()
            })
        }
    }

    func cancelImageModelPreparation() {
        startupRestorationTask?.cancel()
        ModelRestorationPreferences.deferPreparation(.pictures)
        imageModelTicket = UUID(); imageModelTask?.cancel()
        imageModelState = .notInstalled("OpenVision")
    }
    func prepareImageSearchModel(allowDownload: Bool = true, restoring: Bool = false,
                                 root: URL = ModelAssets.storeDir) {
        guard Self.imageUnderstandingAllowed(entitlement), !safeMode, storageComplete, !imageModelPreparing else { return }
        imageModelPreparing = true
        let ticket = UUID(); imageModelTicket = ticket
        imageModelState = restoring ? .loading("OpenVision") : .downloading("OpenVision", progress: 0)
        imageModelTask = Task { [self] in
            defer { imageModelPreparing = false; imageModelTask = nil }
            do {
                if restoring {
                    try await ModelAssets.restoreCachedAsync("openvision-tiny-p8", root: root)
                } else {
                try await ModelAssets.ensureImageModels(allowDownload: allowDownload, root: root) { [weak self] progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.imageModelTicket == ticket, self.imageModelPreparing,
                              Self.imageUnderstandingAllowed(self.entitlement), !self.safeMode else { return }
                        self.imageModelState = progress < 1 ? .downloading("OpenVision", progress: progress) : .installing("OpenVision")
                    }
                }
                }
                try Task.checkCancellation()
                guard imageModelTicket == ticket, Self.imageUnderstandingAllowed(entitlement), !safeMode, storageComplete else { return }
                let model = await Task.detached(priority: .utility) { CLIPEmbedder.load() }.value
                guard imageModelTicket == ticket, !Task.isCancelled,
                      Self.imageUnderstandingAllowed(entitlement), !safeMode else { return }
                guard let model else { throw CocoaError(.fileReadCorruptFile) }
                clipEmbedderLoadedForPro = entitlement.isPro
                guard !restoring || ModelRestorationPreferences.authorized(.pictures) else { return }
                installCLIP(model)
                ModelRestorationPreferences.completed(.pictures)
                imageModelState = .ready(signature: CLIPEmbedder.signature)
                // The startup OCR pass may finish before the restored tower is ready.
                // Resume pixel indexing for existing pictures even when setup required no download.
                scheduleImageUnderstanding()
            } catch {
                guard imageModelTicket == ticket, !Task.isCancelled else { return }
                imageModelState = .failed("OpenVision", message: "Couldn’t prepare image search. Check your connection and available storage, then try again.")
            }
        }
    }

    var clipEmbedder: CLIPEmbedder? {
        let pro = entitlement.isPro
        guard Self.imageUnderstandingAllowed(entitlement), !safeMode else { return nil }
        if clipEmbedderLoadedForPro == pro { return clipEmbedderMemo }
        clipEmbedderLoadedForPro = pro
        // GATE 2, half three: a FREE build never loads a tower. Not "loads it and refuses to
        // search" — the 33 MB of OpenVision is never mapped, so the paid feature costs a free
        // user no memory and no launch time at all.
        guard Self.imageUnderstandingAllowed(entitlement) else {
            clipEmbedderMemo = nil
            DebugLog.write("clip: embedder withheld — \(pro ? "turned off in Settings" : "free build")")
            return nil
        }
        if clipLocalLoadTask == nil {
            let ticket = UUID(); clipLocalLoadTicket = ticket
            clipLocalLoadTask = Task { @MainActor [weak self] in
                let model = await Task.detached(priority: .utility) { CLIPEmbedder.load() }.value
                guard let self, clipLocalLoadTicket == ticket else { return }
                defer { clipLocalLoadTask = nil }
                guard !Task.isCancelled, Self.imageUnderstandingAllowed(entitlement), !safeMode else { return }
                if let model {
                    installCLIP(model)
                    objectWillChange.send(); scheduleImageUnderstanding()
                }
            }
        }
        return nil
    }

    /// An image clip that has been through Vision but carries no vector in the CURRENT
    /// signature. Signature-scoped rather than a boolean, so bumping the model version
    /// re-indexes rather than leaving stale vectors that look fresh.
    static func needsCLIPVector(_ item: ClipItem) -> Bool {
        item.kind == .image
            && !item.isIndexVetoed
            && (item.embeddings[CLIPEmbedder.signature]?.vector.isEmpty ?? true)
    }

    /// Store a pixel vector, in memory and on disk. Empty vectors are DROPPED rather than
    /// persisted: `CLIPEmbedder` returns `[]` on any failure, and writing that would cache
    /// a permanent "already done, scores zero against everything" state that never retries.
    func forgetGemmaImageVectors() {
        guard !safeMode, storageComplete else { return }
        let signature = MediaSearchController.clipboardImageSignature
        for item in items where item.embeddings[signature] != nil {
            guard db?.deleteEmbedding(clipID: item.id, signature: signature) != false else { continue }
            item.embeddings[signature] = nil
        }
        imageUnderstandingRevision += 1; objectWillChange.send()
    }
    func applyGemmaImageVector(_ vector: [Float], to item: ClipItem) -> Bool {
        guard entitlement.isPro, !safeMode, storageComplete, item.kind == .image,
              !item.isIndexVetoed, !SensitiveClipPolicy.requiresAuthentication(item),
              items.contains(where: { $0 === item }), vector.count == 768,
              vector.allSatisfy(\.isFinite), vector.contains(where: { $0 != 0 }) else { return false }
        let signature = MediaSearchController.clipboardImageSignature
        let embedding = ModelEmbedding(vector: vector)
        guard db?.upsertEmbedding(clipID: item.id, model: signature, embedding: embedding) != false else { return false }
        item.embeddings[signature] = embedding
        imageUnderstandingRevision &+= 1
        objectWillChange.send()
        return true
    }

    func applyCLIPVector(_ vector: [Float], to item: ClipItem) {
        guard !vector.isEmpty else { return }
        guard !safeMode else { return }   // frozen store: never persist
        invalidatePhotoTags()
        item.embeddings[CLIPEmbedder.signature] = ModelEmbedding(vector: vector)
        db?.upsertEmbedding(clipID: item.id, model: CLIPEmbedder.signature,
                            embedding: ModelEmbedding(vector: vector))
    }

    /// Free-text query against the PIXELS of image clips — the thing OCR cannot do.
    ///
    /// Returns [] when the embedder is absent or the query does not embed, so a caller can
    /// fall back to the existing text paths without special-casing. Results below the
    /// embedder's own relevance floor are dropped: with 19 images, every query would
    /// otherwise "match" all of them in some order, and a confident ranking of irrelevant
    /// results is worse than an empty one.
    /// BOTH SIDES ARE MEAN-CENTRED, and the feature does not work without it. Raw cosine in
    /// this space returned the same handful of images for every query — measured, not
    /// feared — because all text embeddings share one direction and whichever pictures lie
    /// nearest it win everything. See `CLIPTextMean`.
    ///
    /// The two means are obtained differently on purpose. The TEXT mean is a shipped
    /// constant computed from generic vocabulary, so a query means the same thing on every
    /// machine. The IMAGE mean is the user's own corpus mean, recomputed here: it is the
    /// centre of *this* collection, so centring by it asks "what makes this picture unlike
    /// my other pictures", which is the right question for a clipboard.
    func imagesMatching(_ query: String, limit: Int = 24) -> [(ClipItem, Float)] {
        guard clipEmbedder != nil, let bridge = clipTextBridge else { return [] }
        let raw = bridge.embed(query, query: true)
        return Self.rankImageMatches(queryVector: raw, items: items, limit: limit)
    }

    /// Pure ranking seam: no model loading, clipboard access or persistence.
    static func rankImageMatches(queryVector raw: [Float], items: [ClipItem], limit: Int = 24) -> [(ClipItem, Float)] {
        guard raw.count == CLIPEmbedder.dimension, raw.allSatisfy(\.isFinite), limit > 0 else { return [] }

        let candidates = items.filter {
            $0.kind == .image && !$0.isIndexVetoed && !SensitiveClipPolicy.requiresAuthentication($0)
                && ($0.embeddings[CLIPEmbedder.signature]?.vector.count ?? 0) == raw.count
        }
        // Centring a single picture by itself yields zero. Keep the existing
        // two-picture minimum: the centred relevance floor is not calibrated
        // for raw similarity. Basic/OCR text search remains available.
        guard candidates.count >= 2 else { return [] }
        let q = CLIPEmbedder.centred(raw, by: CLIPTextMean.vector)
        guard !q.isEmpty else { return [] }

        var mean = [Float](repeating: 0, count: q.count)
        for item in candidates {
            let v = item.embeddings[CLIPEmbedder.signature]!.vector
            for i in 0..<q.count { mean[i] += v[i] }
        }
        for i in 0..<mean.count { mean[i] /= Float(candidates.count) }

        return candidates
            .compactMap { item -> (ClipItem, Float)? in
                let stored = item.embeddings[CLIPEmbedder.signature]!.vector
                let centred = CLIPEmbedder.centred(stored, by: mean)
                guard !centred.isEmpty else { return nil }
                let score = CLIPEmbedder.similarity(q, centred)
                return score >= CLIPEmbedder.relevanceFloor ? (item, score) : nil
            }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map { $0 }
    }

    /// Rank clips against a REFERENCE IMAGE from anywhere on disk.
    ///
    /// `similarImages(to:)` already does clip-to-clip, but only between things you have
    /// already copied. This takes any file — a photo you were just sent, a screenshot you
    /// have not copied, a picture from a folder — and asks which of your clips look like it.
    /// The reference never enters the store; it is embedded, compared and discarded.
    ///
    /// Both sides are centred by the CORPUS mean, and note that this is the same mean on
    /// both sides — unlike the text path, which centres the query by a shipped constant and
    /// the images by the corpus. Here the reference IS an image, so it belongs in the same
    /// space as the clips and must be centred the same way. Centring a reference by the text
    /// mean would be a category error that still returns a confident, meaningless ordering.
    func imagesSimilar(toReferenceImage data: Data, limit: Int = 24) -> [(ClipItem, Float)] {
        guard let clip = clipEmbedder else { return [] }
        if referenceImageInput != data {
            referenceImageTask?.cancel()
            referenceImageInput = data; referenceImageVector = []
            let ticket = UUID(); referenceImageTicket = ticket
            referenceImageTask = Task { @MainActor [weak self] in
                let vector = await Task.detached(priority: .utility) { clip.embed(imageData: data) }.value
                guard let self, referenceImageTicket == ticket, referenceImageInput == data else { return }
                guard !Task.isCancelled, Self.imageUnderstandingAllowed(entitlement), !safeMode,
                      !vector.isEmpty else {
                    referenceImageInput = nil; referenceImageVector = []; referenceImageTask = nil
                    return
                }
                referenceImageVector = vector; referenceImageTask = nil
                objectWillChange.send()
            }
        }
        return Self.rankReferenceImages(queryVector: referenceImageVector, items: items, limit: limit)
    }

    static func rankReferenceImages(queryVector raw: [Float], items: [ClipItem],
                                    limit: Int = 24) -> [(ClipItem, Float)] {
        guard !raw.isEmpty, limit > 0 else { return [] }

        let candidates = items.filter {
            $0.kind == .image && !$0.isIndexVetoed
                && ($0.embeddings[CLIPEmbedder.signature]?.vector.count ?? 0) == raw.count
        }
        guard candidates.count >= 2 else { return [] }

        var mean = [Float](repeating: 0, count: raw.count)
        for item in candidates {
            let v = item.embeddings[CLIPEmbedder.signature]!.vector
            for i in 0..<raw.count { mean[i] += v[i] }
        }
        for i in 0..<mean.count { mean[i] /= Float(candidates.count) }

        let query = CLIPEmbedder.centred(raw, by: mean)
        guard !query.isEmpty else { return [] }

        // NO relevance floor here, unlike the text path. "Show me clips like this picture"
        // is a ranking question, not a matching one — the user supplied the reference and
        // wants the closest things to it, even if nothing is a strong match. A floor tuned
        // for free text would silently return nothing for a perfectly reasonable reference.
        return candidates
            .compactMap { item -> (ClipItem, Float)? in
                let stored = item.embeddings[CLIPEmbedder.signature]!.vector
                let centred = CLIPEmbedder.centred(stored, by: mean)
                guard !centred.isEmpty else { return nil }
                return (item, CLIPEmbedder.similarity(query, centred))
            }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map { $0 }
    }

    /// Tags for an image, derived from its PIXELS.
    ///
    /// `tags(of:)` cannot do this. It reads `item.embeddings[EmbedderProvider.active
    /// .signature]` — the text embedder's vector, which for an image comes from OCR. A
    /// photo carrying no recognised text has no such vector, so it gets no tags, appears
    /// under no chip, and is invisible to every basket in `TagBaskets`.
    ///
    /// This scores the tag WORDS through the CLIP text tower against the clip's image
    /// vector. Both live in the same 192-d space, which is the entire reason this is
    /// possible at all, and both are mean-centred for the reason `imagesMatching` documents:
    /// uncentred, every tag scores about the same against every picture.
    ///
    /// Returns tags above the floor, strongest first. Empty is a legitimate and common
    /// answer — a small CLIP genuinely cannot name everything, and inventing a label for a
    /// picture it does not recognise is worse than saying nothing.
    func photoTags(for item: ClipItem, limit: Int = 4) -> [String] {
        guard item.kind == .image, !item.isIndexVetoed,
              clipEmbedder != nil, let bridge = clipTextBridge,
              let raw = item.embeddings[CLIPEmbedder.signature]?.vector,
              !raw.isEmpty else { return [] }

        // The photo basket's own vocabulary — NOT the composed basket. Photo tags describe
        // appearance; folding in Developer's "schema" or Finance's "invoice-number" would
        // ask the image tower to rank words that have no visual form, and it would answer.
        let vocabulary = TagBaskets.photo.tags
        guard !vocabulary.isEmpty else { return [] }

        if let cached = photoTagCache[item.id] { return Array(cached.prefix(limit)) }
        guard photoTagTasks[item.id] == nil, photoTagTasks.count < 8 else { return [] }
        let textVectors = vocabulary.map { bridge.embed("a photo of \($0)") }
        guard textVectors.allSatisfy({ !$0.isEmpty }) else { return [] }
        let others = items.compactMap {
            $0.kind == .image && !$0.isIndexVetoed
                ? $0.embeddings[CLIPEmbedder.signature]?.vector : nil
        }.filter { $0.count == raw.count }
        guard others.count >= 2 else { return [] }
        let generation = photoTagGeneration
        let id = item.id
        photoTagTasks[id] = Task { @MainActor [weak self, weak item] in
            let result = await Task.detached(priority: .utility) { () -> [String] in
                var mean = [Float](repeating: 0, count: raw.count)
                for v in others { for i in 0..<v.count { mean[i] += v[i] } }
                for i in 0..<mean.count { mean[i] /= Float(others.count) }
                let centred = CLIPEmbedder.centred(raw, by: mean)
                guard !centred.isEmpty else { return [] }
                return zip(vocabulary, textVectors).compactMap { tag, text -> (String, Float)? in
                    let q = CLIPEmbedder.centred(text, by: CLIPTextMean.vector)
                    guard !q.isEmpty else { return nil }
                    let score = CLIPEmbedder.similarity(q, centred)
                    return score >= CLIPEmbedder.relevanceFloor ? (tag, score) : nil
                }.sorted { $0.1 > $1.1 }.map(\.0)
            }.value
            guard let self, generation == photoTagGeneration else { return }
            photoTagTasks[id] = nil
            guard let item, !Task.isCancelled, !item.isIndexVetoed,
                  items.contains(where: { $0 === item }), !safeMode,
                  Self.imageUnderstandingAllowed(entitlement),
                  item.embeddings[CLIPEmbedder.signature]?.vector == raw else { return }
            if photoTagCache.count >= 64 { photoTagCache.removeAll() }
            photoTagCache[id] = result
            objectWillChange.send()
        }
        return []
    }

    /// How many image clips carry a pixel vector in the current signature. Drives the
    /// Settings readout, so "semantic image search" cannot claim to be on while nothing
    /// is indexed.
    var clipIndexedImageCount: Int {
        items.filter {
            $0.kind == .image && !($0.embeddings[CLIPEmbedder.signature]?.vector.isEmpty ?? true)
        }.count
    }

    /// How many clips currently hold recognised text. Drives the Settings count, so the
    /// user can see what "forget" would actually erase before pressing it.
    var recognisedImageCount: Int {
        items.filter { !($0.ocrText ?? "").isEmpty }.count
    }

    /// Erase every recognised text and print, in memory and on disk.
    ///
    /// This is what makes the Settings toggle honest. Turning recognition OFF stops
    /// future analysis but cannot un-read what was already read; without this button the
    /// only way to undo it would be deleting the clips themselves.
    ///
    /// Rows go back to NULL, not "": if the user re-enables recognition later, they
    /// should be analysed again rather than being permanently marked "nothing there".
    func forgetImageUnderstanding() {
        guard !safeMode else {
            DebugLog.write("safe mode: refusing to forget recognised text")
            return
        }
        imageTask?.cancel()
        imageTask = nil
        referenceImageTask?.cancel(); referenceImageTask = nil
        referenceImageTicket = UUID(); referenceImageInput = nil; referenceImageVector = []
        invalidatePhotoTags()
        // ORDER IS THE POINT: every delete must happen BEFORE
        // `forgetAllImageUnderstanding()`, whose last act is `vacuum()`.
        //
        // This loop used to run AFTER that call. The rows were deleted correctly and every
        // assertion about them passed — `SELECT count(*)` returns 0 either way — but they
        // were freed into pages the VACUUM had already compacted, so the bytes stayed in
        // unallocated space. That is precisely the failure `forgetAllImageUnderstanding`'s
        // own doc comment exists to prevent: "content-derived bytes must not linger in free
        // pages ... a delete button that does not delete, which is worse than no button."
        // The compaction was there; the deletions simply arrived after it.
        //
        // Merged into one loop so the ordering is structural rather than remembered. A
        // second loop below the vacuum call is the shape of the bug, and it reads as
        // harmless tidying — which is why it survived review.
        for item in items where item.kind == .image {
            item.ocrText = nil
            item.imageFeature = nil
            // The vector was computed FROM the recognised text, so it has to go too —
            // otherwise the words remain reachable through semantic search after the
            // user was told they were forgotten.
            item.embeddings = [:]
            db?.deleteEmbeddings(clipID: item.id)
        }
        db?.forgetAllImageUnderstanding()
        rebuildTagIndex()
        imageUnderstandingRevision &+= 1
        objectWillChange.send()
    }

    /// Images most visually similar to this one, nearest first.
    ///
    /// Cosine on the stored print, which orders the same way as Vision's own distance
    /// because the print is L2-normalised. Only prints from the SAME revision are
    /// comparable — revision 1 emits 2048 floats and revision 2 emits 768 — so a
    /// mismatched row is skipped rather than scored against a different space.
    func similarImages(to item: ClipItem, limit: Int = 12) -> [ClipItem] {
        guard let mine = item.imageFeature, !mine.vector.isEmpty else { return [] }
        return items
            .filter { $0.id != item.id && !$0.isIndexVetoed }
            .compactMap { other -> (ClipItem, Float)? in
                guard let theirs = other.imageFeature,
                      theirs.revision == mine.revision,
                      theirs.vector.count == mine.vector.count else { return nil }
                return (other, ImageUnderstanding.similarity(mine.vector, theirs.vector))
            }
            .sorted { $0.1 > $1.1 }
            .prefix(limit)
            .map(\.0)
    }

    /// Decrypted image bytes, or nil when the payload is missing or unreadable.
    ///
    /// The nil case is why the caller must store the empty marker explicitly: `Crypto.open`
    /// FAILS OPEN for strings, so an unreadable value elsewhere surfaces as ciphertext
    /// rather than as an error. Here we get a real nil and must not mistake it for
    /// "analysed, found nothing".
    func decryptedPayload(_ item: ClipItem) -> Data? {
        guard let file = item.payloadFile,
              let stored = try? Data(contentsOf: dir.appendingPathComponent(file))
        else { return nil }
        return Crypto.open(stored)
    }

    // MARK: - Moving to another Mac

    /// Proof the launch load was complete, for the archive path.
    ///
    /// Exposed read-only and nothing more. `Database.CompleteHistory.init` is fileprivate
    /// to `Database.swift`, so nobody downstream can manufacture one — the export's
    /// completeness guard is a value the caller cannot forge rather than a `Bool` they can
    /// forget to pass.
    var archiveProof: Database.CompleteHistory? { historyProof }

    /// Every dismissed `(tag, clip)` pair — authored data, so it travels in the archive.
    var userTagDismissalList: [Database.UserTagDismissal] {
        (db?.userTagDismissals()).map { Array($0) } ?? []
    }

    /// Write the whole history to `url` as one encrypted file. A PURE READ of this store.
    func exportArchive(to url: URL, passphrase: String,
                       acknowledgingUnreadable: Bool = false,
                       progress: (Double, String) -> Void = { _, _ in })
        -> Result<HistoryArchiveIO.ExportReport, HistoryArchive.ArchiveError> {
        guard historyProof != nil, storageComplete else {
            return .failure(.historyNotProvenComplete)
        }
        guard passphrase.count >= HistoryArchive.passphraseMinimumLength else {
            return .failure(.passphraseTooShort(passphrase.count))
        }
        if let refusal = HistoryArchiveIO.healthRefusal(safeMode: safeMode) {
            return .failure(refusal)
        }

        // The startup proof becomes stale after an ordinary capture, trim or deletion.
        // Pair a fresh complete read with its own token, without replacing the live
        // objects or refreshing the proof used by destructive maintenance. A failed
        // write can leave the UI ahead of SQLite, so completeness alone is insufficient:
        // exporting either side of a divergence would silently omit authored data.
        guard let db, case .complete(let snapshot, let proof) = db.loadAllStatus(),
              Self.archiveSnapshot(snapshot, matches: items) else {
            return .failure(.historyNotProvenComplete)
        }
        return HistoryArchiveIO.export(items: snapshot, proof: proof, directory: dir,
                                       dismissals: userTagDismissalList, safeMode: safeMode,
                                       to: url, passphrase: passphrase,
                                       acknowledgingUnreadable: acknowledgingUnreadable,
                                       progress: progress)
    }

    /// Compare exactly what the archive carries, independently of display order and
    /// derived caches. Check UUID uniqueness BEFORE constructing a dictionary: SQLite
    /// can hold differently cased spellings of the same UUID as distinct TEXT keys.
    private static func archiveSnapshot(_ snapshot: [ClipItem], matches live: [ClipItem]) -> Bool {
        guard snapshot.count == live.count else { return false }
        let snapshotIDs = Set(snapshot.map(\.id))
        let liveIDs = Set(live.map(\.id))
        guard snapshotIDs.count == snapshot.count, liveIDs.count == live.count,
              snapshotIDs == liveIDs else { return false }
        let liveByID = Dictionary(uniqueKeysWithValues: live.map { ($0.id, $0) })
        return snapshot.allSatisfy { stored in
            guard let visible = liveByID[stored.id] else { return false }
            return HistoryArchiveIO.archiveClip(stored) == HistoryArchiveIO.archiveClip(visible)
                && archiveFeature(stored) == archiveFeature(visible)
        }
    }

    private static func archiveFeature(_ item: ClipItem) -> HistoryArchive.FeatureRecord? {
        guard let feature = item.imageFeature, !feature.vector.isEmpty else { return nil }
        // Preserve Float32 bit patterns, including NaNs, rather than Float equality.
        return HistoryArchive.FeatureRecord(revision: feature.revision,
            vectorB64: HistoryArchive.vectorBase64(feature.vector))
    }

    /// Phase B: read the file into quarantine inside this store's directory. Nothing in
    /// the store is touched, and any failure removes the staging folder.
    func stageImport(from url: URL, passphrase: String,
                     progress: (Double, String) -> Void = { _, _ in })
        -> Result<HistoryArchiveIO.Staged, HistoryArchive.ArchiveError> {
        HistoryArchiveIO.stage(url: url, passphrase: passphrase, into: dir,
                               safeMode: safeMode, storageComplete: storageComplete,
                               hasProof: historyProof != nil, progress: progress)
    }

    /// What one import actually did. Three skip counts, not one: "already here" and
    /// "a duplicate of something you already had" are different facts and the user should
    /// be told which.
    struct ImportTally {
        var imported = 0
        var skippedSameID = 0
        var skippedSameContent = 0
        var failed = 0
        var payloadsMoved = 0
        var payloadsAlreadyPresent = 0
        var dismissals = 0
        var snapshotPath: String?
        var historyLimitNote: String?
        /// Clips in the file that did not land because the history limit had no room. NOT a
        /// loss: the file still holds them. The note carries the words; this carries the number.
        var leftInFile = 0
        var refusal: HistoryArchive.ArchiveError?
        var seconds: Double = 0

        var summaryLine: String {
            if let refusal { return refusal.message }
            var line = "Imported \(imported) · \(skippedSameID) already here · "
                     + "\(skippedSameContent) duplicate\(skippedSameContent == 1 ? "" : "s") "
                     + "of clips you already had · \(failed) failed."
            if let note = historyLimitNote { line += " " + note }
            if let snapshotPath {
                line += " A snapshot of your previous history is at "
                      + ((snapshotPath as NSString).lastPathComponent) + "."
            }
            return line
        }
    }

    /// Phase C: commit a staged import, once.
    ///
    /// Deliberately NOT routed through `add`, and every one of these would be wrong here:
    /// `add` dedups on `signature` and bumps `lastUsedAt = Date()` (flattening four years
    /// of history into today); it runs `Detectors.scan` and ASSIGNS `flags`/`shape`,
    /// discarding both the exported verdict and any flag bit a newer build wrote; it calls
    /// `trim()`, which would evict the destination's own older clips AND unlink their
    /// payload files to make room; it embeds synchronously on the main actor; it plays
    /// the capture sound once per clip; and it inserts at `items[0]` and re-sorts per clip,
    /// which is O(n²) over thousands of rows.
    ///
    /// Instead: `Database.insert` inside one `Database.transaction`, exactly like
    /// `encryptSourceAppIfNeeded` — the house pattern, verbatim. `insert` re-seals every
    /// value under THIS Mac's key via `Crypto.sealStrict`, so the fail-closed property is
    /// INHERITED rather than re-implemented, and it write-throughs `item.imageFeature`, so
    /// the Vision prints land inside the same transaction as their rows.
    ///
    /// - Parameter liftLimit: the user's answer to "turn the history limit off first?". Has no
    ///   effect when the limit is already off. Declined, the import lands what fits under the
    ///   stored limit and the rest stay in the file — see `importPlan`.
    @discardableResult
    func ingestImported(_ staged: HistoryArchiveIO.Staged,
                        liftLimit: Bool = true) -> ImportTally {
        let started = Date()
        var tally = ImportTally()
        func finish(_ t: ImportTally) -> ImportTally {
            var out = t
            out.seconds = Date().timeIntervalSince(started)
            return out
        }
        // Re-checked at COMMIT time, not only when the button was enabled.
        guard !safeMode else {
            HistoryArchiveIO.discard(staged)
            tally.refusal = .storeFrozen
            return finish(tally)
        }
        guard let db else {
            HistoryArchiveIO.discard(staged)
            tally.refusal = .noDatabase
            return finish(tally)
        }

        // C1. SNAPSHOT, WAL-consistent. Follows the convention already in this store's own
        //     directory (`ditto.sqlite.backup-…`, `.pre-derived-tags`, `.pre-w4` were all
        //     made by hand); this one is made by `VACUUM INTO`, so it is atomic.
        let stamp = DateFormatter()
        stamp.dateFormat = "yyyyMMdd-HHmmss"
        stamp.locale = Locale(identifier: "en_US_POSIX")
        let snapshot = dir.appendingPathComponent(
            "ditto.sqlite.pre-import-\(stamp.string(from: Date()))")
        if hasRoomForSnapshot() {
            if db.snapshot(to: snapshot.path) { tally.snapshotPath = snapshot.path }
        } else {
            DebugLog.write("import: not enough free disk for a pre-import snapshot")
        }

        // C2. FILTER — by id AND by signature. `add` dedups on `signature`, so "no two
        //     live clips share a signature" is an invariant the rest of the app assumes;
        //     an import that inserted a signature-duplicate would break it and make
        //     `items.first(where: { $0.signature == … })` bump an arbitrary one.
        let existingIDs = Set(items.map(\.id))
        var seenSignatures = Set(items.map(\.signature))
        var toWrite: [ClipItem] = []
        for item in staged.clips {
            if existingIDs.contains(item.id) { tally.skippedSameID += 1; continue }
            guard seenSignatures.insert(item.signature).inserted else {
                tally.skippedSameContent += 1
                continue
            }
            toWrite.append(item)
        }

        // C3. FIT, decided BEFORE the inserts — see `ImportPlan`. Nothing lands that the next
        //     capture would evict, and the rows follow what is STORED, never what was asked:
        //     should the lift ever fail to take, the fit rule still holds and the cost is a
        //     deferral rather than a deletion.
        let unpinnedHere = items.filter { !$0.pinned }.count
        let asked = Self.importPlan(limitBefore: historyLimit, unpinnedHere: unpinnedHere,
                                    lift: liftLimit)
        if asked.lifts { historyLimit = 0 }
        let plan = historyLimit == asked.limitAfter ? asked
            : Self.importPlan(limitBefore: historyLimit, unpinnedHere: unpinnedHere, lift: false)
        if let room = plan.room {
            let unpinned = toWrite.filter { !$0.pinned }
                                  .sorted { $0.lastUsedAt > $1.lastUsedAt }
            if unpinned.count > room {
                tally.leftInFile = unpinned.count - room
                toWrite = toWrite.filter(\.pinned) + Array(unpinned.prefix(room))
            }
        }
        tally.historyLimitNote = plan.outcome(
            admittedUnpinned: toWrite.filter { !$0.pinned }.count,
            leftInFile: tally.leftInFile)

        // C4. MOVE the payloads. Same volume, so each rename is atomic. Payloads land
        //     BEFORE the rows, so the worst case is an orphan payload — harmless,
        //     content-addressed, swept later by a pass holding its own completeness token
        //     — rather than a row whose image is missing.
        var moved: [String] = []
        var moveFailure: String?
        // Payloads follow the ROWS: a clip that stayed in the file must not leave its image
        // behind as an orphan. (`stagedPayloads` holds main names; thumbs are derived below.)
        let wanted = Set(toWrite.compactMap(\.payloadFile))
        for name in staged.stagedPayloads where wanted.contains(name) {
            let from = staged.stagingDirectory.appendingPathComponent(name)
            let to = dir.appendingPathComponent(name)
            do { try FileManager.default.moveItem(at: from, to: to) }
            catch { moveFailure = name; break }
            moved.append(name)
            let thumb = (name as NSString).deletingPathExtension + "-thumb.png"
            let thumbFrom = staged.stagingDirectory.appendingPathComponent(thumb)
            if FileManager.default.fileExists(atPath: thumbFrom.path) {
                try? FileManager.default.moveItem(at: thumbFrom,
                                                  to: dir.appendingPathComponent(thumb))
            }
        }
        func rollBack() {
            for name in moved {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                let thumb = (name as NSString).deletingPathExtension + "-thumb.png"
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(thumb))
            }
            HistoryArchiveIO.discard(staged)
        }
        if let moveFailure {
            rollBack()
            tally.refusal = .cannotWrite("\(moveFailure) could not be put in place")
            return finish(tally)
        }

        // C5. COMMIT, once.
        guard case .counted(let before) = db.clipCountStatus() else {
            rollBack()
            tally.refusal = .noDatabase
            return finish(tally)
        }
        var written = 0
        var dismissed = 0
        let committed = db.transaction {
            for item in toWrite where db.insert(item) { written += 1 }
            for d in staged.dismissals where db.addUserTagDismissal(tag: d.tag,
                                                                    clipID: d.clipID) {
                dismissed += 1
            }
        }
        // RE-READ the count from the database rather than trusting the tally: `transaction`
        // decides `committed` BEFORE running COMMIT, and a disk-full at commit time reports
        // success from every individual insert.
        let after = db.clipCountStatus()
        guard committed, written == toWrite.count,
              after == .counted(before + toWrite.count) else {
            rollBack()
            tally.failed = toWrite.count
            tally.refusal = .cannotWrite("the history could not be written — nothing was "
                                         + "imported")
            DebugLog.write("import: ROLLED BACK — committed \(committed), wrote "
                           + "\(written)/\(toWrite.count), count \(after)")
            return finish(tally)
        }

        tally.imported = written
        tally.dismissals = dismissed
        tally.payloadsMoved = moved.count
        tally.payloadsAlreadyPresent = staged.payloadsAlreadyPresent

        // C6. RELOAD from disk, so `items` is what the database now holds rather than what
        //     this function believes it wrote.
        reloadAfterImport()
        HistoryArchiveIO.discard(staged)

        // C7. INDEX. Both arms: text vectors here, CLIP image vectors in the image pass.
        reindexStale()
        scheduleImageUnderstanding()
        DebugLog.write("import: \(written) clip(s), \(moved.count) image(s), "
                       + "\(dismissed) dismissal(s)")
        return finish(tally)
    }

    /// Re-read everything after a commit, and rebuild every derived index from it.
    func reloadAfterImport() {
        guard let db else { return }
        let load = db.loadAllStatus()
        if case .complete(let rows, let token) = load {
            items = rows
            historyProof = token
        }
        storageComplete = load.isComplete
        unreadableClipCount = items.filter { Crypto.isSealed($0.text) }.count
        sortStable()
        rebuildTagIndex()
        rebuildUserTagIndex()
    }

    /// Roughly: is there room for a copy of the database plus a margin.
    private func hasRoomForSnapshot() -> Bool {
        let dbPath = dir.appendingPathComponent("ditto.sqlite").path
        let size = (try? FileManager.default.attributesOfItem(atPath: dbPath)[.size] as? Int)
            .flatMap { $0 } ?? 0
        guard let free = try? dir.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            .volumeAvailableCapacity else { return true }
        return free > size + 64 * 1024 * 1024
    }

    lazy var agentWrites = AgentWriteController(
        save: { [weak self] id, text in await self?.saveAgentNote(id: id, text: text) ?? false },
        sensitive: { !Detectors.scan(text: $0, kind: .text, sourceApp: "Cliphoard Agent").flags.isEmpty })

    // MARK: Mutations

    /// Explicitly approved agent notes never touch the pasteboard, deduplicate by
    /// content, trim history, or perform inference on the acknowledgement path.
    @discardableResult
    func saveAgentNote(id: UUID, text: String) async -> Bool {
        guard !safeMode, storageComplete, Database.acceptsAgentNote(text), let db else { return false }
        let revision = agentNoteHistoryRevision
        guard await db.saveAgentNoteInBackground(id: id, text: text) else { return false }
        // A commit can succeed while the user deletes/reloads history. Refuse stale
        // publication rather than resurrecting a deleted row in memory. False here
        // means acknowledgement is unavailable, NOT proof that no commit occurred.
        guard self.db === db, !safeMode, storageComplete,
              revision == agentNoteHistoryRevision else { return false }
        if let existing = items.first(where: { $0.id == id }) {
            return existing.kind == .text && existing.text.utf8.elementsEqual(text.utf8)
                && existing.sourceApp == "Cliphoard Agent" && existing.pinned
                && existing.userTags == ["agent-note", "agent-share"] && existing.flags.isEmpty
                && existing.rtf == nil && existing.payloadFile == nil && existing.filePath == nil
                && existing.colorHex == nil && existing.ocrText == nil
        }
        // A durable commit already happened. Publish it even if the bridge was
        // disconnected during the await; disconnect cannot undo approved storage.
        let now = Date()
        let item = ClipItem(id: id, kind: .text, text: text, rtf: nil, payloadFile: nil,
                            filePath: nil, colorHex: nil, createdAt: now, lastUsedAt: now,
                            pinned: true, sourceApp: "Cliphoard Agent", useCount: 0,
                            userTags: ["agent-note", "agent-share"])
        items.append(item)
        sortStable()
        addToUserTagIndex(item)
        lastAddedID = item.id
        // Existing scheduler owns model work; saving can finish before it starts.
        Task { [weak self] in
            await Task.yield()
            self?.reindexStale()
        }
        return true
    }

    func add(_ item: ClipItem) {
        item.userTags = ClipItem.normalizedUserTags(item.userTags)
        // Drop a consecutive duplicate, but bump it to the front instead.
        if let existing = items.first(where: { $0.signature == item.signature }) {
            existing.lastUsedAt = Date()
            move(existing, toFront: true)
            lastAddedID = existing.id
            db?.updateMeta(existing)
            return
        }
        // Tier-1 detector pass (design §5). SYNCHRONOUS, and deliberately ordered
        // BEFORE the CoreML embed and BEFORE the SQLite write: it is sub-millisecond
        // against a tens-of-milliseconds forward pass, and running it first is the
        // only thing that lets a detector VETO indexing of a secret. Exactly one
        // scan per added clip — the dedup path above returns before reaching here,
        // and nothing re-scans in a loop over history.
        let verdict = Detectors.scan(text: SemanticRanker.searchText(item),
                                     kind: item.kind, sourceApp: item.sourceApp)
        item.flags = verdict.flags
        item.shape = verdict.shape
        // Belt and braces: `scan` already applies the §3.9 origin rule, but the
        // quarantine is the one signal that must hold even if the content pass
        // ever bails early, so OR it in explicitly rather than assume.
        if Detectors.isSensitiveSource(item.sourceApp) { item.flags.insert(.quarantined) }

        // Embed + tag at ingest (for the active model) so semantic search is
        // ready immediately. Skipped in the `off` tier, which uses no vectors.
        // NB: the clip's KIND is whatever deterministic detection decided — we no
        // longer let embeddings reclassify it (that put non-URLs into Links).
        if item.isIndexVetoed {
            // Fail closed: a secret or a quarantined clip is excluded from the
            // CoreML index entirely — it is never sent through the model and any
            // vector it somehow arrived with is dropped before it can be stored.
            // The clip is still persisted (sealed) and still shows in history; it
            // simply has no vector, so semantic search cannot surface it.
            item.embeddings = [:]
        } else if DeepSearch.level != .off && ClipIndexer.isStale(item) {
            ClipIndexer.index(item)
        }
        items.insert(item, at: 0)
        trim()
        // Keep the pinned-first / recency order consistent with every other path.
        sortStable()
        // Incrementally index the new item rather than rebuilding the whole map.
        // `trim()` may have evicted other (unpinned) items; drop those too so the
        // index stays in sync with `items`.
        pruneTagIndexToItems()
        addToTagIndex(item)
        pruneUserTagIndexToItems()
        addToUserTagIndex(item)
        lastAddedID = item.id
        // SAFE MODE STOPS WRITES, not just migrations.
        //
        // This guard was missing, and it cost real clips: a process that could not reach
        // the keychain entered safe mode, correctly refused every migration — and then
        // went on capturing, sealing each new clip with an ephemeral key that dies when
        // the process does. Nine clips were written that way in one session before anyone
        // noticed, every one of them unreadable the moment the app quit.
        //
        // Keeping the clip in memory means it is still visible and pastable for this
        // session, which is the most that can honestly be offered: writing it would
        // manufacture a row nobody can ever open.
        if safeMode {
            unsavedClipCount += 1
            DebugLog.write("safe mode: NOT persisting a new clip — it would be sealed with "
                           + "a key this process cannot store, and unreadable after quit")
        } else {
            db?.insert(item)
        }
        // Recognition runs off the capture path — this only schedules. The dedup branch
        // above returns before reaching here, so a re-copied screenshot never re-analyses.
        if item.kind == .image { scheduleImageUnderstanding() }
        if EmbedderProvider.active is GemmaTextEmbedder { reindexStale() }
        Feedback.playCapture()
    }

    /// Add multiple clips in a single atomic batch (multi-file copy or folder load).
    /// Preserves exact `incoming` order (index 0 lands newest), deduplicates by signature,
    /// optionally merges a folder tag onto both new and existing clips, commits in one
    /// SQLite transaction, and plays capture feedback once.
    @discardableResult
    func addBatch(
        _ incoming: [ClipItem],
        mergeTag: String? = nil,
        bumpExisting: Bool = true,
        playSound: Bool = true
    ) -> FolderLoader.BatchLoadResult {
        guard !incoming.isEmpty else {
            return FolderLoader.BatchLoadResult(added: 0, updated: 0, deduplicated: 0, trimmed: 0)
        }
        let normalizedTag = mergeTag.flatMap { ClipItem.normalizedUserTags([$0]).first }
        var lookup: [String: ClipItem] = [:]
        lookup.reserveCapacity(items.count + incoming.count)
        for existing in items where lookup[existing.signature] == nil {
            lookup[existing.signature] = existing
        }

        let latestUnpinned = items.lazy.filter { !$0.pinned }.map(\.lastUsedAt).max() ?? .distantPast
        let step = 0.0001 // 0.1 ms between batch items so order is exact without pushing into the future
        let minAnchor = latestUnpinned.addingTimeInterval(Double(incoming.count) * step + 0.001)
        let anchor = max(Date(), minAnchor)
        var added = 0
        var updated = 0
        var deduplicated = 0
        var newItems: [ClipItem] = []
        var metaUpdated: [ClipItem] = []
        var tagUpdated: [ClipItem] = []
        var newestItem: ClipItem?

        for (idx, item) in incoming.enumerated() {
            item.userTags = ClipItem.normalizedUserTags(item.userTags)
            let stamp = anchor.addingTimeInterval(-Double(idx) * step)
            if let existing = lookup[item.signature] {
                deduplicated += 1
                if let tag = normalizedTag, !existing.userTags.contains(tag) {
                    if !safeMode {
                        removeFromUserTagIndex(existing)
                        existing.userTags = ClipItem.normalizedUserTags(existing.userTags + [tag])
                        addToUserTagIndex(existing)
                        tagUpdated.append(existing)
                        updated += 1
                    }
                }
                if bumpExisting {
                    existing.lastUsedAt = stamp
                    metaUpdated.append(existing)
                }
                if newestItem == nil { newestItem = existing }
                continue
            }

            if let tag = normalizedTag, !item.userTags.contains(tag) {
                item.userTags = ClipItem.normalizedUserTags(item.userTags + [tag])
            }
            let verdict = Detectors.scan(text: SemanticRanker.searchText(item),
                                         kind: item.kind, sourceApp: item.sourceApp)
            item.flags = verdict.flags
            item.shape = verdict.shape
            if Detectors.isSensitiveSource(item.sourceApp) { item.flags.insert(.quarantined) }

            if item.isIndexVetoed {
                item.embeddings = [:]
            } else if DeepSearch.level != .off && ClipIndexer.isStale(item) {
                ClipIndexer.index(item)
            }
            item.createdAt = stamp
            item.lastUsedAt = stamp
            lookup[item.signature] = item
            newItems.append(item)
            if newestItem == nil { newestItem = item }
            added += 1
        }

        if !newItems.isEmpty {
            items.insert(contentsOf: newItems, at: 0)
        }
        let beforeTrim = items.count
        trim()
        let trimmed = max(0, beforeTrim - items.count)
        sortStable()

        pruneTagIndexToItems()
        for item in newItems { addToTagIndex(item) }
        pruneUserTagIndexToItems()
        for item in newItems { addToUserTagIndex(item) }
        if let newestItem { lastAddedID = newestItem.id }

        if safeMode {
            unsavedClipCount += newItems.count
        } else if !newItems.isEmpty || !metaUpdated.isEmpty || !tagUpdated.isEmpty {
            _ = db?.transaction {
                for item in newItems { _ = db?.insert(item) }
                for item in metaUpdated { db?.updateMeta(item) }
                for item in tagUpdated { _ = db?.updateUserTags(item) }
            }
        }

        if newItems.contains(where: { $0.kind == .image }) { scheduleImageUnderstanding() }
        if !newItems.isEmpty, EmbedderProvider.active is GemmaTextEmbedder { reindexStale() }
        objectWillChange.send()
        if playSound && (added > 0 || bumpExisting) { Feedback.playCapture() }
        return FolderLoader.BatchLoadResult(added: added, updated: updated, deduplicated: deduplicated, trimmed: trimmed)
    }

    /// Entries pre-classified under a preset tag — O(1) lookup, no dot products.
    func items(taggedWith tagID: Int) -> [ClipItem] { tagIndex[tagID] ?? [] }

    func items(withUserTag tag: String) -> [ClipItem] {
        guard let normalized = ClipItem.normalizedUserTags([tag]).first else { return [] }
        return userTagIndex[normalized] ?? []
    }

    var distinctUserTags: [String] { allUserTags() }

    /// Every distinct user tag currently in use, sorted — the autocomplete source.
    /// Read straight off the index, so it never scans `items`.
    func allUserTags() -> [String] { userTagIndex.keys.sorted() }

    /// Add one user tag to a clip (no-op if already present). Writes through the
    /// sealed DB column first; a refused write leaves both clip and index untouched.
    @discardableResult
    func addUserTag(_ tag: String, to item: ClipItem) -> Bool {
        guard let normalized = ClipItem.normalizedUserTags([tag]).first else { return false }
        guard !item.userTags.contains(normalized) else { return true }
        return updateUserTags(item, to: item.userTags + [normalized])
    }

    /// Remove one user tag from a clip (no-op if absent).
    @discardableResult
    func removeUserTag(_ tag: String, from item: ClipItem) -> Bool {
        guard let normalized = ClipItem.normalizedUserTags([tag]).first else { return false }
        guard item.userTags.contains(normalized) else { return true }
        return updateUserTags(item, to: item.userTags.filter { $0 != normalized })
    }

    /// Suggestion dismissals (spec §5.1) — persisted sealed, so a dismissed tag is
    /// never re-offered for that clip.
    @discardableResult
    func dismissSuggestedUserTag(_ tag: String, for item: ClipItem) -> Bool {
        // A dismissal is keyed by the tag TEXT, which is ciphertext-derived on an
        // unreadable row — so a frozen store would persist a permanent dismissal for a
        // label the user never saw.
        guard !safeMode else { return false }
        return db?.addUserTagDismissal(tag: tag, clipID: item.id) ?? false
    }

    func dismissedUserTags(for item: ClipItem) -> Set<String> {
        db?.dismissedUserTags(forClip: item.id) ?? []
    }

    /// Replace a clip's user labels and update storage/index atomically from the
    /// caller's perspective. A failed sealed DB write restores the prior labels.
    ///
    /// Refuses while frozen, and this one is NOT merely defensive. `Crypto.open(String)`
    /// fails OPEN — it returns its input unchanged when nothing on the keyring decrypts
    /// it — and the clips scan feeds that straight into `userTags(fromText:)`. So an
    /// unreadable row's labels in memory ARE the `enc1:` ciphertext parsed as labels.
    ///
    /// DO NOT ASSUME THE SEAL WILL REFUSE AND SAVE YOU. This comment used to claim that a
    /// keychain denial makes `sealStrict` refuse, so only the RATIO term was dangerous.
    /// That is false, and it was false on the machine it was written on.
    ///
    /// `sealStrict` gates on `keyIsEphemeral` and on nothing else — not
    /// `decryptionHealthy`, not `keychainAccessDenied`. Those flags are set by reads of
    /// DIFFERENT keychain accounts, and `resolveKey` explicitly clears the ephemeral mark
    /// before its fallback, so nothing forces them to agree. The instance observed here:
    /// `readBlobStatus` tries the data-protection keychain first for every account and
    /// falls through to the legacy one only on `errSecItemNotFound`, and -25320
    /// (`errSecInDarkWake`) can ONLY be produced in the legacy branch — the
    /// data-protection keychain has no ACLs and cannot dark-wake-fail. So the canary fell
    /// through and died while the key came back durably. Measured, twice, independently:
    /// canary unreadable, store frozen, `sealStrict` succeeds and round-trips.
    ///
    /// Worse, `decryptionHealthy` also goes false when the canary was READ and did not
    /// DECRYPT — a durable key that is the wrong one, the exact signature of the 210-clip
    /// loss, and the state in which these labels ARE ciphertext. So the guard below is
    /// load-bearing under EVERY safe-mode term, not just the ratio. The tag editor sat
    /// live next to a Delete button that was already disabled.
    @discardableResult
    func updateUserTags(_ item: ClipItem, to tags: [String]) -> Bool {
        guard !safeMode else {
            DebugLog.write("safe mode: refusing a user-tag write — an unreadable row's "
                           + "labels are its ciphertext parsed as tags, and sealing them "
                           + "destroys the real ones")
            return false
        }
        let old = item.userTags
        removeFromUserTagIndex(item)
        item.userTags = ClipItem.normalizedUserTags(tags)
        guard db?.updateUserTags(item) ?? false else {
            item.userTags = old
            addToUserTagIndex(item)
            return false
        }
        addToUserTagIndex(item)
        objectWillChange.send()
        return true
    }

    /// Entries matching a facet-cube constraint set, in `items` order. Standard
    /// facet semantics: values within the same dimension are OR'd, and different
    /// dimensions are AND'd — e.g. {code, python} means "Content type is code AND
    /// Language is python", while {python, javascript} means "python OR javascript".
    /// Resolved from the tag index (union the buckets per dimension, intersect
    /// across dimensions), so it stays O(selected buckets) — no dot products.
    func items(matchingFacets facets: Set<Int>, userTags: Set<String> = []) -> [ClipItem] {
        guard !facets.isEmpty || !userTags.isEmpty else { return items }
        // Group the selected tag ids by the dimension they belong to. A flat
        // basket (no dimensions) puts every selection in one group → pure OR.
        var byDimension: [Int: Set<Int>] = [:]
        for tag in facets {
            let d = TagSpace.dimension(ofTag: tag) ?? -1
            byDimension[d, default: []].insert(tag)
        }
        var matched: Set<UUID>?
        for (_, selected) in byDimension {
            var union: Set<UUID> = []
            for tag in selected { for it in (tagIndex[tag] ?? []) { union.insert(it.id) } }
            matched = matched.map { $0.intersection(union) } ?? union
            if matched?.isEmpty == true { return [] }
        }
        let normalizedUserTags = ClipItem.normalizedUserTags(Array(userTags))
        if !normalizedUserTags.isEmpty {
            var union: Set<UUID> = []
            for tag in normalizedUserTags {
                for item in userTagIndex[tag] ?? [] { union.insert(item.id) }
            }
            matched = matched.map { $0.intersection(union) } ?? union
            if matched?.isEmpty == true { return [] }
        }
        let keep = matched ?? []
        return items.filter { keep.contains($0.id) }
    }

    /// Rebuild derived buckets in short UI-actor slices. A newer request cancels
    /// the old pass; publication rechecks model, basket, threshold and item order.
    /// Nothing is persisted, and cold model vectors never become authoritative.
    func rebuildTagIndex() {
        tagRebuildGeneration &+= 1
        let generation = tagRebuildGeneration
        tagRebuildTask?.cancel()
        let snapshot = items
        let signature = EmbedderProvider.active.signature
        let basket = TagBaskets.active.fingerprint
        let threshold = TagSpace.assignmentThreshold
        let ids = snapshot.map(\.id)
        let vectors = TagSpace.vectors(using: EmbedderProvider.active)
        tagIndex = [:] // Never expose buckets from the previous basket while rebuilding.
        guard vectors.allSatisfy({ !$0.isEmpty }) else {
            readyTagSpace = nil; tagIndex = [:]; tagRebuildTask = nil
            return
        }
        readyTagSpace = signature + "#" + basket
        tagRebuildTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var index: [Int: [ClipItem]] = [:]
            var slice = ContinuousClock.now
            for item in snapshot {
                guard !Task.isCancelled, generation == tagRebuildGeneration,
                      signature == EmbedderProvider.active.signature,
                      basket == TagBaskets.active.fingerprint else { return }
                for tag in tags(of: item) { index[tag, default: []].append(item) }
                if slice.duration(to: .now) >= .milliseconds(2) {
                    await Task.yield()
                    slice = .now
                }
            }
            guard !Task.isCancelled, generation == tagRebuildGeneration,
                  signature == EmbedderProvider.active.signature,
                  basket == TagBaskets.active.fingerprint else { return }
            guard ids == items.map(\.id), threshold == TagSpace.assignmentThreshold else {
                rebuildTagIndex(); return
            }
            let current = Set(items.filter { !$0.isIndexVetoed }.map(\.id))
            tagIndex = index.mapValues { $0.filter { current.contains($0.id) } }
            tagRebuildTask = nil
            objectWillChange.send()
        }
    }

    private func rebuildUserTagIndex() {
        var index: [String: [ClipItem]] = [:]
        for item in items {
            item.userTags = ClipItem.normalizedUserTags(item.userTags)
            for tag in item.userTags { index[tag, default: []].append(item) }
        }
        userTagIndex = index
    }

    private func addToUserTagIndex(_ item: ClipItem) {
        var order: [UUID: Int] = [:]
        for (index, candidate) in items.enumerated() { order[candidate.id] = index }
        guard order[item.id] != nil else { return }
        for tag in item.userTags {
            var bucket = userTagIndex[tag] ?? []
            if !bucket.contains(where: { $0.id == item.id }) { bucket.append(item) }
            bucket.sort { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
            userTagIndex[tag] = bucket
        }
    }

    private func removeFromUserTagIndex(_ item: ClipItem) {
        for (tag, bucket) in userTagIndex {
            let pruned = bucket.filter { $0.id != item.id }
            if pruned.isEmpty { userTagIndex[tag] = nil } else { userTagIndex[tag] = pruned }
        }
    }

    private func pruneUserTagIndexToItems() {
        let live = Set(items.map(\.id))
        for (tag, bucket) in userTagIndex {
            let pruned = bucket.filter { live.contains($0.id) }
            if pruned.isEmpty { userTagIndex[tag] = nil } else { userTagIndex[tag] = pruned }
        }
    }

    /// The active-model tag ids attached to a clip, or an empty list.
    /// A clip's tag ids, DERIVED from its cached vector under the active embedder
    /// and the active basket. Never stored.
    ///
    /// This is the fix. An id is a positional index into `TagBaskets.active.tags`, so
    /// a stored id does not become INVALID when the vocabulary changes — it becomes
    /// WRONG, resolving to a different word. Deriving means the ids cannot disagree
    /// with the vocabulary, because there is no second copy to disagree with and no
    /// marker that can claim they are current while they are not.
    ///
    /// A clip with no vector for the active model yields NO tags rather than a wrong
    /// answer. That is also the correct answer during the window before the real
    /// embedder finishes loading — which is why nothing here depends on the order in
    /// which the store and the embedder are constructed. Every ordering yields the
    /// right answer or no answer, never a wrong one.
    ///
    /// The veto is applied HERE, at the single point of derivation, rather than left
    /// to whichever purge happened to run first: a secret must not reach the tag index
    /// even if some future path leaves a vector behind.
    func tags(of item: ClipItem) -> [Int] {
        if item.kind == .file && item.ocrText != nil && (!ContentAnalysisPreferences.fileTextAllowed(item) || !ContentAnalysisPreferences.documentTags) { return [] }
        guard !item.isIndexVetoed,
              let emb = item.embeddings[EmbedderProvider.active.signature] else { return [] }
        return ClipIndexer.tags(for: emb.vector, embedder: EmbedderProvider.active)
    }

    /// Insert `item` into each of its active-model tag buckets at the position
    /// dictated by the current `items` order, so the bucket contents stay
    /// byte-for-byte identical to a full `rebuildTagIndex()`. O(tags · bucket)
    /// instead of O(n · tags).
    ///
    /// Buckets are re-ordered to `items` order on insert. This matters because
    /// other paths (markUsed / togglePin / dedup-bump) reorder `items` *without*
    /// re-indexing — exactly as the original full-rebuild-on-add code did, which
    /// would re-sort the whole bucket on the next add — so a stale relative order
    /// must not survive a new-item add.
    private func addToTagIndex(_ item: ClipItem) {
        invalidatePhotoTags()
        // Map every item to its index in `items` so buckets can be kept in the
        // same order a full rebuild (which iterates `items`) would produce.
        var order: [UUID: Int] = [:]
        order.reserveCapacity(items.count)
        for (i, it) in items.enumerated() { order[it.id] = i }
        guard order[item.id] != nil else { return }
        for tag in tags(of: item) {
            var bucket = tagIndex[tag] ?? []
            bucket.append(item)
            bucket.sort { (order[$0.id] ?? .max) < (order[$1.id] ?? .max) }
            tagIndex[tag] = bucket
        }
    }

    /// Re-sort the buckets containing `item` back into `items` order after a move
    /// reshuffled `items`. Only the moved item's own buckets can be affected, so
    /// this stays cheap (O(itemTags · bucket)).
    private func repositionInTagIndex(_ item: ClipItem) {
        for tag in tags(of: item) {
            guard var bucket = tagIndex[tag] else { continue }
            ClipOrdering.reposition(item, in: &bucket)
            tagIndex[tag] = bucket
        }
    }

    private func repositionInUserTagIndex(_ item: ClipItem) {
        for tag in item.userTags {
            guard var bucket = userTagIndex[tag] else { continue }
            ClipOrdering.reposition(item, in: &bucket)
            userTagIndex[tag] = bucket
        }
    }

    /// Remove `item` from every tag bucket it appears in, dropping now-empty
    /// buckets so the map matches a full rebuild (which never holds empty keys).
    private func removeFromTagIndex(_ item: ClipItem) {
        invalidatePhotoTags()
        for (tag, bucket) in tagIndex {
            guard bucket.contains(where: { $0.id == item.id }) else { continue }
            let pruned = bucket.filter { $0.id != item.id }
            if pruned.isEmpty { tagIndex[tag] = nil } else { tagIndex[tag] = pruned }
        }
    }

    /// Drop any tag-bucket entries for items no longer in `items` (e.g. evicted by
    /// `trim()`), dropping now-empty buckets. Keeps incremental updates in sync
    /// without a full rebuild.
    private func pruneTagIndexToItems() {
        invalidatePhotoTags()
        let live = Set(items.map { $0.id })
        for (tag, bucket) in tagIndex {
            guard bucket.contains(where: { !live.contains($0.id) }) else { continue }
            let pruned = bucket.filter { live.contains($0.id) }
            if pruned.isEmpty { tagIndex[tag] = nil } else { tagIndex[tag] = pruned }
        }
    }

    /// Point the store at the now-active model: rebuild the tag index for its
    /// cached tags and fill in any clips it hasn't embedded yet.
    func embeddingBecameReady() {
        objectWillChange.send()
        let embedder = EmbedderProvider.active
        let tagSpace = embedder.signature + "#" + TagBaskets.active.fingerprint
        // Query readiness only redraws search. A whole-history tag pass is needed
        // once per complete vocabulary, not once for every query or tag vector.
        if readyTagSpace != tagSpace,
           TagSpace.vectors(using: embedder).allSatisfy({ !$0.isEmpty }) { rebuildTagIndex() }
        if indexingSignature != embedder.signature { reindexStale() }
    }

    func refreshForActiveModel() {
        rebuildTagIndex()
        reindexStale()
    }

    /// Embed only the entries the active model hasn't processed yet (a clip the
    /// model already embedded — e.g. on a round-trip model switch — is skipped).
    /// Runs in the background, yields between items so the UI stays responsive,
    /// and is resumable — an interrupted pass leaves the rest for next time.
    func reindexStale() {
        // FROZEN STORES DO NOT RE-INDEX. Three destructive acts live below and safe
        // mode's own log promises none of them will happen ("No migration, re-seal or
        // re-index will run; nothing will be deleted"):
        //
        //   1-2. the two vetoed purges DELETE rows (`deleteEmbeddings`,
        //        `deleteImageFeature`), and
        //   3.   `upsertEmbedding` overwrites a good vector with one computed from the
        //        row's CIPHERTEXT — `Crypto.open` fails open, so `item.text` is `enc1:…`
        //        while frozen. `ClipIndexer.isStale` then reports false FOREVER, so the
        //        healthy launch that could have computed the real vector never revisits it.
        //
        // Do not assume the seal refuses and saves you: under the ratio term the key is
        // perfectly healthy, and it succeeds on the canary-denied path too (see
        // `updateUserTags`). This is the `add` guard's reasoning applied to a bulk pass.
        //
        // `backfillDetectorFlagsIfNeeded` performs the identical vetoed purge and already
        // sits below the safe-mode early return, so deferring here is consistency, not a
        // fresh judgement. ACCEPTED COST, recorded rather than left to be discovered: a
        // clip vetoed since it was indexed keeps a searchable vector for this degraded
        // session, and it is purged on the next healthy launch.
        guard !safeMode else {
            DebugLog.write("safe mode: NOT re-indexing — vectors here would be computed "
                           + "from ciphertext, and the vetoed purges delete rows")
            return
        }
        let embedder = EmbedderProvider.active
        let sig = embedder.signature
        indexingSignature = sig
        indexingGeneration &+= 1
        let generation = indexingGeneration
        indexingTask?.cancel(); indexingTask = nil; indexing = nil
        // A vetoed clip is permanently "stale" (it has no vector and never will),
        // so it must be filtered out HERE rather than skipped inside the loop —
        // otherwise a background pass would both re-offer it to the model and
        // report a total it can never reach. This is the re-index half of the
        // §5 veto: housekeeping must not quietly undo an ingest-time decision.
        // PURGE before filtering: a clip can BECOME vetoed after it was indexed
        // (the denylist grows, a detector improves). Skipping it in later passes
        // stops NEW leaks but leaves the old vector in memory and on disk — the
        // secret stays searchable. Drop those vectors first, then filter.
        for item in items where item.isIndexVetoed && !item.embeddings.isEmpty {
            item.embeddings = [:]
            db?.deleteEmbeddings(clipID: item.id)
        }
        // Prints too, and on their own predicate — a clip can hold a print with no
        // vectors, so folding this into the loop above would silently miss it. A
        // perceptual print of a vault screenshot is not readable text, but it still
        // confirms the user was looking at that exact screen.
        for item in items where item.isIndexVetoed && item.imageFeature != nil {
            item.imageFeature = nil
            db?.deleteImageFeature(clipID: item.id)
        }
        let stale = items.filter { ClipIndexer.isStale($0) && !$0.isIndexVetoed }
        guard !stale.isEmpty else { return }
        let total = stale.count
        let started = Date()
        indexing = IndexingProgress(done: 0, total: total, etaSeconds: nil)
        indexingTask?.cancel()
        indexingTask = Task { @MainActor [self] in
            var done = 0
            for item in stale {
                if Task.isCancelled { break }
                let text = SemanticRanker.searchText(item)
                if let gemma = embedder as? GemmaTextEmbedder {
                    let vector = await gemma.vector(text, admit: { [weak self, weak item] in
                        guard let self, let item else { return false }
                        return !self.safeMode && self.indexingGeneration == generation
                            && EmbedderProvider.active.signature == sig
                            && self.items.contains(where: { $0 === item })
                            && !item.isIndexVetoed && SemanticRanker.searchText(item) == text
                    })
                    guard !Task.isCancelled, generation == indexingGeneration,
                          EmbedderProvider.active.signature == sig else { break }
                    guard !safeMode, items.contains(where: { $0 === item }), !item.isIndexVetoed,
                          SemanticRanker.searchText(item) == text else { continue }
                    if ClipIndexer.isUsable(vector, dimension: embedder.dimension) {
                        item.embeddings[sig] = ModelEmbedding(vector: vector)
                    }
                } else { ClipIndexer.index(item) }
                if let emb = item.embeddings[sig] {
                    db?.upsertEmbedding(clipID: item.id, model: sig, embedding: emb)
                }
                done += 1
                if done % 8 == 0 || done == total {
                    let elapsed = Date().timeIntervalSince(started)
                    let eta = done > 0 ? elapsed / Double(done) * Double(total - done) : nil
                    indexing = IndexingProgress(done: done, total: total, etaSeconds: eta)
                    await Task.yield()
                }
            }
            guard generation == indexingGeneration else { return }
            rebuildTagIndex()
            indexing = nil
            indexingTask = nil
            DebugLog.write("reindexed \(done) stale items → \(sig)")
        }
    }

    func togglePin(_ item: ClipItem) {
        guard items.contains(where: { $0.id == item.id }) else { return }
        item.pinned.toggle()
        ClipOrdering.reposition(item, in: &items)
        // Toggling the pin moves only this item across the pinned boundary; other
        // items keep their relative order, so repositioning just this item's
        // buckets keeps tagIndex identical to a full rebuild (BL-08 correctness).
        repositionInTagIndex(item)
        repositionInUserTagIndex(item)
        db?.updateMeta(item)
    }

    func delete(_ item: ClipItem) {
        // Refuse while frozen. Safe mode is the state in which every clip renders as
        // `enc1:` gibberish — so it actively MANUFACTURES the motive to delete data that
        // is fully recoverable once the keychain is reachable again. This also unlinks
        // the image payload, so a click here is permanent.
        guard !safeMode else {
            DebugLog.write("safe mode: refusing delete — the clips are unreadable, not lost")
            return
        }
        items.removeAll { $0.id == item.id }
        removePayload(item)
        removeFromTagIndex(item)
        removeFromUserTagIndex(item)
        db?.delete(id: item.id)
    }

    /// Clear everything that is not pinned.
    func clearUnpinned() {
        guard !safeMode else {
            DebugLog.write("safe mode: refusing clear-unpinned — this would destroy every "
                           + "recoverable clip on the strength of a display problem")
            return
        }
        let removed = items.filter { !$0.pinned }
        items.removeAll { !$0.pinned }
        removed.forEach(removePayload)
        rebuildTagIndex()
        rebuildUserTagIndex()
        db?.deleteUnpinned()
    }

    func markUsed(_ item: ClipItem) {
        item.lastUsedAt = Date()
        item.useCount += 1
        move(item, toFront: true)
        db?.updateMeta(item)
    }

    // MARK: Querying

    func filtered(kind: ClipKind?, query: String, pinnedOnly: Bool,
                  facets: Set<Int> = [], userTags: Set<String> = [],
                  time: TimeFilter = .any) -> [ClipItem] {
        var result = items
        if pinnedOnly { result = result.filter { $0.pinned } }
        if let kind { result = result.filter { $0.kind == kind } }
        if time.isActive { result = result.filter { time.contains($0.createdAt) } }
        if !facets.isEmpty || !userTags.isEmpty {
            let keep = Set(items(matchingFacets: facets, userTags: userTags).map { $0.id })
            result = result.filter { keep.contains($0.id) }
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !q.isEmpty {
            result = result.filter {
                $0.text.lowercased().contains(q)
                || ($0.filePath?.lowercased().contains(q) ?? false)
                || ($0.colorHex?.lowercased().contains(q) ?? false)
                // Recognised image text — this is what lets Exact mode find a screenshot
                // by a word visible inside it, which is most of the feature's value.
                //
                // This filter carries NO veto, deliberately and by long-standing design:
                // a vetoed clip still matches by exact substring, because the veto is
                // about the MODEL, not about retrieval — the user copied that text and can
                // see it in the panel. Recognised text is different, because the user
                // never typed it. What keeps it safe is not a check here but the WRITE: a
                // withheld result is stored as "", and `q` is guaranteed non-empty three
                // lines up, so `"".contains(q)` is always false.
                //
                // Note this reads `ocrText` DIRECTLY, not through `searchText` — unlike
                // the two ranking paths, which get the same protection via searchText's
                // empty-to-caption fallback. Same outcome, two different mechanisms; worth
                // knowing, because changing either one alone would not be obviously wrong.
                || (($0.kind != .file || ContentAnalysisPreferences.fileTextAllowed($0))
                    && ($0.ocrText?.lowercased().contains(q) ?? false))
                || $0.userTags.contains { $0.contains(q) }
            }
        }
        return result
    }

    func counts() -> [ClipKind: Int] {
        var d: [ClipKind: Int] = [:]
        for item in items { d[item.kind, default: 0] += 1 }
        return d
    }

    // MARK: Helpers

    private func move(_ item: ClipItem, toFront: Bool) {
        guard items.contains(where: { $0.id == item.id }) else { return }
        ClipOrdering.reposition(item, in: &items)
        repositionInUserTagIndex(item)
        // Reordering `items` shifts where `item` sits inside its tag buckets.
        // Keep the buckets in `items` order so the index stays identical to a full
        // rebuild without paying for one on every bump (markUsed / dedup).
        repositionInTagIndex(item)
    }

    private func sortStable() {
        items.sort(by: ClipOrdering.precedes)
    }

    private func removePayload(_ item: ClipItem) {
        mediaSearch.discard(item.id)
        if let f = item.payloadFile {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(f))
            // Remove the sidecar thumbnail too.
            let thumb = (f as NSString).deletingPathExtension + "-thumb.png"
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(thumb))
        }
    }

    private func trim() {
        guard historyLimit > 0 else { return } // 0 = unlimited

        // SAFE MODE DELETES NOTHING. This ran ahead of the write guard and was itself
        // ungated, so a frozen store would add a clip to memory, persist nothing — and
        // still evict the oldest REAL clips, removing their payload files and rows.
        // Deleting old data while storing none is a straight loss, and it is the exact
        // failure class this whole effort exists to remove.
        //
        // Two of my own changes opened it: freezing writes but not deletes turned a
        // trade of new-for-old into a deletion, and making the freeze unconditional on
        // canary health made that state far more reachable. Each was right alone.
        //
        // It also fires with no capture at all, because the history-limit setter calls
        // this directly — so changing that setting while degraded used to delete
        // immediately. And the safe-mode message promises "nothing will be deleted",
        // which was false while this ran. A promise in a log is still a promise.
        guard !safeMode else { return }

        let unpinned = items.filter { !$0.pinned }
        guard unpinned.count > historyLimit else { return }
        let toRemove = Array(unpinned.suffix(unpinned.count - historyLimit))
        toRemove.forEach(removePayload)
        let removeIDs = Set(toRemove.map { $0.id })
        items.removeAll { removeIDs.contains($0.id) }
        db?.delete(ids: toRemove.map { $0.id })
        pruneUserTagIndexToItems()
    }

    // MARK: Migration

    /// One-time import of an old `history.json` into the database, then archive it.
    private func migrateLegacyJSONIfNeeded() {
        let jsonURL = dir.appendingPathComponent("history.json")
        // A LIVE database is required. The guard used to be `(db?.clipCount() ?? 0) == 0`,
        // which is SATISFIED when the handle is nil — so a failed sqlite open ran the
        // import, inserted nothing, and still reached the delete below.
        //
        // `.counted(0)` and not `== 0`: a count that could not be TAKEN is now
        // `.unavailable` and matches no pattern here, so an unreadable database can no
        // longer present itself as an empty one ready to receive an import.
        guard let db, case .counted(0) = db.clipCountStatus(),
              let data = try? Data(contentsOf: jsonURL) else { return }
        let decoded: [ClipItem]
        do { decoded = try JSONDecoder().decode([ClipItem].self, from: data) }
        catch {
            NSLog("Cliphoard: legacy history decode failed: \(error) — keeping history.corrupt.json (sealed)")
            // Never leave plaintext clip history on disk. Seal the bytes (enc1:
            // marker) before archiving so at-rest recovery is possible without
            // exposing passwords/tokens the legacy file may contain. Fail CLOSED:
            // if sealing fails we skip the archive rather than write plaintext.
            if let sealed = Crypto.sealStrict(data) {
                try? sealed.write(to: dir.appendingPathComponent("history.corrupt.json"), options: .atomic)
                try? FileManager.default.setAttributes(
                    [.posixPermissions: 0o600],
                    ofItemAtPath: dir.appendingPathComponent("history.corrupt.json").path)
            }
            return
        }
        for item in decoded {
            // Fold legacy single-vector fields into the per-model cache.
            if item.embeddings.isEmpty, let v = item.vector {
                item.embeddings[item.vectorModel ?? "hashing-256"] =
                    ModelEmbedding(vector: v)
            }
            item.vector = nil; item.vectorModel = nil
        }
        // COUNT what actually landed. This discarded every insert result, so a pass in
        // which every write refused — exactly what a fail-closed seal does under a doomed
        // key — still proceeded to delete the original.
        var imported = 0
        // The transaction's OWN result matters, and discarding it left the delete firing
        // on a lost import: `transaction` decides `committed` before running COMMIT, and a
        // failure there is only logged — so on a disk-full at commit time every insert
        // reported true, the count matched, the archive sealed and verified, and the
        // original was deleted with an empty database. Counting the rows was necessary and
        // not sufficient.
        let committed = db.transaction { for item in decoded where db.insert(item) { imported += 1 } }
        // Re-read the database rather than trusting the tally, the same write-then-verify
        // discipline applied to the archive file a few lines below.
        // `.counted(decoded.count)`, so a verification that could not RUN keeps the
        // original rather than reading as agreement.
        let storedAfter = db.clipCountStatus()
        guard committed, imported == decoded.count,
              storedAfter == .counted(decoded.count) else {
            NSLog("Cliphoard: legacy import did not complete "
                  + "(committed=\(committed), inserted=\(imported)/\(decoded.count), "
                  + "stored=\(storedAfter)) — KEEPING history.json. Nothing was deleted.")
            DebugLog.write("migrate-legacy: \(imported)/\(decoded.count) — original kept")
            return
        }
        // Archive the JSON so we don't re-import (and as a safety backup), but
        // never as plaintext: this is exactly the upgrade audience at-rest
        // encryption is meant to protect. Seal the bytes (enc1: marker) into
        // history.migrated.json, then remove the original plaintext history.json.
        // Fail CLOSED: only delete the plaintext original once a SEALED archive is
        // safely written — never write a plaintext archive, never delete without one.
        // VERIFY THE ARCHIVE EXISTS BEFORE DELETING THE ORIGINAL. The write result was
        // discarded and the delete ran unconditionally inside this block, so the same
        // disk-full or permissions failure that lost the archive also destroyed the only
        // readable copy. The diagnostic archive tool re-reads and counts its own output
        // before deleting anything; this path did not.
        guard let sealed = Crypto.sealStrict(data) else {
            NSLog("Cliphoard: could not seal the legacy archive — keeping history.json.")
            return
        }
        let archiveURL = dir.appendingPathComponent("history.migrated.json")
        do { try sealed.write(to: archiveURL, options: .atomic) } catch {
            NSLog("Cliphoard: legacy archive write failed (\(error)) — keeping history.json.")
            return
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: archiveURL.path)
        // Read it back and confirm it is the size we wrote before removing the original.
        guard let check = try? Data(contentsOf: archiveURL), check.count == sealed.count else {
            NSLog("Cliphoard: legacy archive did not read back intact — keeping history.json.")
            return
        }
        try? FileManager.default.removeItem(at: jsonURL)
        DebugLog.write("migrated \(decoded.count) clips from history.json → sqlite (archive sealed)")
    }
}
