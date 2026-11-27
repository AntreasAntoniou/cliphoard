import SwiftUI
import Combine

/// View-model backing the floating bar. Holds the search/filter state and the
/// current keyboard selection, and exposes intents the controller wires up.
@MainActor
final class PanelViewModel: ObservableObject {
    /// Only committed input participates in ranking and media request identity.
    @Published var query: String = "" { didSet { searchInput.reset(to: query) } }
    let searchInput = SearchInputController()
    private var searchInputObserver: AnyCancellable?
    private var searchTimingObserver: AnyCancellable?
    @Published var activeKind: ClipKind? = nil
    @Published var pinnedOnly: Bool = false
    /// Time window over `createdAt` (chip selection). A `when:` token typed in the
    /// query overrides this for that search.
    @Published var timeFilter: TimeFilter = .any
    /// Selected facet-cube constraints (tag ids). Within a dimension OR'd, across
    /// dimensions AND'd — see `ClipStore.items(matchingFacets:)`.
    @Published var activeFacets: Set<Int> = []
    @Published var activeUserTags: Set<String> = []
    @Published var selection: Int = 0
    /// Bumped each time the bar is presented so the UI can reset scroll/state.
    @Published var presentToken: Int = 0
    /// Set by keyboard navigation to request the strip scroll a card into view.
    /// Mouse clicks deliberately do NOT set this — a clicked card is already
    /// under the cursor, so re-centering it would feel like lag.
    @Published var scrollRequest: Int = 0
    /// Settings is hosted separately; notify after the value changes so window
    /// focus callbacks can already see the new presentation state.
    @Published var showSettings: Bool = false {
        didSet { if showSettings != oldValue { onSettingsChange?(showSettings) } }
    }
    var onSettingsChange: ((Bool) -> Void)?
    /// The quick-options popover owns keys/focus while it is presented.
    @Published var showSearchOptions = false {
        didSet { if showSearchOptions != oldValue { onSearchOptionsChange?(showSearchOptions) } }
    }
    var onSearchOptionsChange: ((Bool) -> Void)?
    @Published var requestedSettingsSection: String?
    @Published var settingsFocusRequest = UUID()

    func presentProSettings() {
        requestedSettingsSection = "cliphoard-pro"
        settingsFocusRequest = UUID()
        showSettings = true
    }

    /// Clip currently expanded into the detail supercard.
    ///
    /// Observed with `didSet`, NOT `$inspectedItem.sink`: `@Published` emits in `willSet`,
    /// before the stored value changes, and the panel's resign-key exemption reads this
    /// property directly. Presenting the inspector makes the bar resign key, so the
    /// exemption must already see the new value when the callback runs.
    @Published var inspectedItem: ClipItem? { didSet { onInspectorChange?(inspectedItem) } }
    /// Fired after `inspectedItem` changes, with the new value (`nil` means closed).
    var onInspectorChange: ((ClipItem?) -> Void)?
    /// Whether the inspector should scroll directly to its tag editor.
    @Published var inspectorFocusTags: Bool = false

    /// A picture chosen from disk to search BY, rather than a typed query. Holds the file's
    /// bytes, not a URL: the reference must survive the file being moved or deleted while
    /// the panel is open, and re-reading it per keystroke would be absurd.
    ///
    /// Deliberately NOT persisted. A reference image is a question you are asking right now,
    /// not a filter you want to find still applied tomorrow — and silently restoring one on
    /// launch would make the panel look broken for the same reason a stuck search box does.
    @Published var referenceImage: (name: String, data: Data)? {
        didSet { cachedResultsKey = nil; objectWillChange.send() }
    }

    let store: ClipStore

    /// Forwards `store.objectWillChange` so that `results` (a plain computed
    /// property reading `store`) participates in SwiftUI's update cycle. Without
    /// this, `ContentView` observed two objects and the live data path (`store`)
    /// could update without driving a `body` re-evaluation through `model`.
    private var storeObserver: AnyCancellable?
    private var mediaObserver: AnyCancellable?

    /// Invoked when the user commits a clip (Enter / double click). The `plain`
    /// flag requests "paste as plain text" (Option held at commit time).
    var onPaste: ((ClipItem, _ plain: Bool) -> Void)?
    /// Invoked when the user dismisses the bar (Esc).
    var onClose: (() -> Void)?
    /// Invoked to copy a clip onto the system clipboard without pasting (⌘C/⌃C).
    var onCopy: ((ClipItem) -> Void)?

    /// Invoked to run a file verb (Open / Reveal in Finder / Copy Path) on a `.file` clip.
    var onFileVerb: ((ClipItem, FileVerb) -> Void)?
    /// Invoked to pick a folder and load its files into Cliphoard.
    var onLoadFolder: (() -> Void)?

    /// The `clickCount` of the mouse-down that is about to become a tap.
    ///
    /// SwiftUI's tap action cannot see its own event: measured on macOS 26.6,
    /// `NSApp.currentEvent` inside a `.onTapGesture` action was an unrelated `mouseMoved`
    /// with `clickCount == 1`. And stacking `.onTapGesture(count: 2)` makes SwiftUI hold
    /// the SINGLE tap back for the double-click interval — measured at ~0.35 s — which
    /// would put a visible lag on selecting any card. So `AppDelegate`'s local
    /// `.leftMouseDown` monitor, which runs inside `NSApplication.sendEvent` and therefore
    /// BEFORE the tap (also measured), records the count here and `click` reads it.
    /// Not `@Published`: it drives no view.
    var lastClickCount = 1

    /// True while WE have deliberately put a system window above the panel — currently the
    /// `NSOpenPanel` behind "search by image".
    ///
    /// The panel hides when it resigns key, which is right for "user clicked away" and wrong
    /// for "user opened the file picker we just offered them". Without this, choosing a
    /// reference image dismissed the whole interface and the results only appeared after
    /// summoning it again — the search worked, but nobody could see it happen.
    ///
    /// The inspector sheet already needed the same exemption (`inspectedItem != nil`). This
    /// is the second case, which is why it is a NAMED flag rather than a third ad-hoc
    /// condition bolted onto the resign handler.
    var isPresentingSystemPanel = false

    /// Ask the panel to take key focus back. Needed after a modal closes: the panel is still
    /// on screen but no longer key, so the results are visible and the keyboard does nothing.
    @Published var reviewingAgentRequests = false
    var isReviewingAgentRequests: Bool { reviewingAgentRequests && !store.agentWrites.pendingNotes.isEmpty }

    var onRequestFocus: (() -> Void)?

    init(store: ClipStore) {
        self.store = store
        searchInput.onCommit = { [weak self] value in
            self?.query = value
            self?.resetSelection()
        }
        searchInputObserver = searchInput.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        searchTimingObserver = NotificationCenter.default.publisher(for: SearchTiming.changed)
            .receive(on: RunLoop.main).sink { [weak self] _ in
                self?.searchInput.setTiming(.current())
            }
        mediaObserver = store.mediaSearch.objectWillChange.sink { [weak self] _ in
            self?.cachedResultsKey = nil
            self?.objectWillChange.send()
        }
        // Republish store changes so the two-object observation collapses into
        // one deterministic update path — fixes the live-while-open refresh case.
        storeObserver = store.objectWillChange.sink { [weak self] _ in
            // Any store mutation (add/delete/pin/reclassify/embedder switch)
            // invalidates the memoized results, closing the staleness windows the
            // (count, lastAddedID) key alone would miss.
            self?.cachedResultsKey = nil
            self?.objectWillChange.send()
        }
    }

    /// Identity of the inputs `results` depends on. When this is unchanged we
    /// return the cached array instead of recomputing (BL-10b) — `.essence`
    /// otherwise re-runs dot-products over every item on each read (several
    /// times per `body` pass and per keystroke).
    ///
    /// The store revision proxy is `(items.count, lastAddedID)`: adds and
    /// removes change the count (and adds also bump `lastAddedID`), so they
    /// invalidate the cache.
    ///
    /// That pair is not sufficient on its own — an in-place mutation touching neither
    /// goes undetected — and image recognition is exactly such a mutation: it rewrites an
    /// existing clip's searchable text without adding or removing anything. Without
    /// `imageRevision` here, a screenshot stays unfindable until the next copy, and the
    /// whole feature reads as broken. Hence a real counter rather than another proxy.
    private struct ResultsKey: Equatable {
        let query: String
        let requestContext: String
        let activeKind: ClipKind?
        let pinnedOnly: Bool
        let timeFilter: TimeFilter
        let facets: Set<Int>
        let userTags: Set<String>
        let mode: SearchMode
        let itemCount: Int
        let lastAddedID: UUID?
        let imageRevision: Int
        /// Byte count is a sufficient proxy — two different references almost never
        /// share a size, and a full hash per read would cost more than the recompute.
        let referenceBytes: Int
    }

    private var cachedResultsKey: ResultsKey?
    private var cachedResults: [ClipItem] = []

    var results: [ClipItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = ResultsKey(
            query: q,
            requestContext: searchRequestKey,
            activeKind: activeKind,
            pinnedOnly: pinnedOnly,
            timeFilter: timeFilter,
            facets: activeFacets,
            userTags: activeUserTags,
            mode: DeepSearch.mode,
            itemCount: store.items.count,
            lastAddedID: store.lastAddedID,
            imageRevision: store.imageUnderstandingRevision,
            referenceBytes: referenceImage?.data.count ?? 0
        )
        if key == cachedResultsKey { return cachedResults }

        let value = computeResults(query: q)
        cachedResultsKey = key
        cachedResults = value
        return value
    }

    /// Pure computation behind `results`. `q` is the already-trimmed query. A
    /// `when:` token in the query is parsed out and applied as the effective time
    /// window (overriding the chip); the remaining text drives the match. The
    /// time + facet-cube scope applies in every mode.
    private func computeResults(query raw: String) -> [ClipItem] {
        let parsed = WhenToken.parse(raw)
        let time = parsed.filter ?? timeFilter
        let q = parsed.rest.trimmingCharacters(in: .whitespacesAndNewlines)

        let modality = SearchPreferences.modality()
        let capabilities = SearchPreferences.capabilities()
        let scoped = store.filtered(kind: activeKind, query: "", pinnedOnly: pinnedOnly,
                                    facets: activeFacets, userTags: activeUserTags, time: time)
        var lanes: [SearchModality: [UUID]] = [:]
        if (modality == .text || modality == .all), (modality == .text || capabilities.contains(.text, pro: store.entitlement.isPro)) {
            lanes[.text] = textResults(query: q, time: time).map(\.id)
        }
        if (modality == .images || modality == .all), (store.entitlement.isPro && (modality == .images || capabilities.images)), capabilities.imageModel == .clip {
            let images = scoped.filter { $0.kind == .image && !SensitiveClipPolicy.requiresAuthentication($0) && !$0.isIndexVetoed }
            let ids = Set(images.map(\.id))
            if let reference = referenceImage, modality == .images {
                lanes[.images] = store.imagesSimilar(toReferenceImage: reference.data, limit: 200).map { $0.0.id }.filter { ids.contains($0) }
            } else if q.isEmpty { lanes[.images] = images.map(\.id) }
            else if store.clipEmbedder != nil { lanes[.images] = store.imagesMatching(q, limit: 200).map { $0.0.id }.filter { ids.contains($0) } }
        }
        if store.mediaSearch.resultContext == searchRequestKey, store.mediaSearch.allowed, store.mediaSearch.prepared {
            for lane in [SearchModality.images, .audio, .video] where (modality == lane || modality == .all) && (store.entitlement.isPro && (modality == lane || capabilities.contains(lane, pro: true))) {
                if lane == .images && capabilities.imageModel != .gemma2 { continue }
                lanes[lane] = store.mediaSearch.matches.filter { $0.modality == lane && store.mediaSearch.visibleClip($0.clipID) != nil }.map(\.clipID)
            }
        }
        return Self.combineSearchResults(query: q, scoped: scoped, lanes: lanes,
            balanceCLIPPictures: modality == .all && capabilities.imageModel == .clip
                && capabilities.contains(.images, pro: store.entitlement.isPro),
            browseChronologically: referenceImage == nil || modality != .images)
    }

    /// Shared by the actual panel and synthetic search regressions without a DB.
    static func combineSearchResults(query: String, scoped: [ClipItem], lanes: [SearchModality: [UUID]],
                                     balanceCLIPPictures: Bool = false,
                                     browseChronologically: Bool = true) -> [ClipItem] {
        if browseChronologically && query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // Browsing has no relevance signal. Duplicate membership (for example
            // a picture with OCR) must not outrank newer clips in history.
            let included = Set(lanes.values.flatMap { $0 })
            return scoped.filter { included.contains($0.id) }
        }
        let byID = Dictionary(uniqueKeysWithValues: scoped.map { ($0.id, $0) })
        var categories = lanes
        if balanceCLIPPictures {
            // In All + CLIP, OCR and pixels are two ways to find the same
            // picture category, not two votes against a text-only match.
            // Fuse them within Images first. Explicit Text retains its OCR
            // results, and no image or text result is fabricated here.
            let textual = lanes[.text] ?? []
            let ocrPictures = textual.filter { byID[$0]?.kind == .image }
            categories[.text] = textual.filter { byID[$0]?.kind != .image }
            categories[.images] = SearchPreferences.fuse([
                .text: ocrPictures, .images: lanes[.images] ?? []
            ])
        }
        return SearchPreferences.fuse(categories).compactMap { byID[$0] }
    }

    private func textResults(query q: String, time: TimeFilter) -> [ClipItem] {
        // Exact (or empty query) → substring filter, scoped by kind/pin/time/facets.
        if DeepSearch.mode == .exact || q.isEmpty {
            return store.filtered(kind: activeKind, query: q, pinnedOnly: pinnedOnly,
                                  facets: activeFacets, userTags: activeUserTags, time: time)
        }
        // Kind/pinned/time/facet scope first (no substring), then semantic search.
        let scoped = store.filtered(kind: activeKind, query: "", pinnedOnly: pinnedOnly,
                                    facets: activeFacets, userTags: activeUserTags, time: time)
        let embedder = EmbedderProvider.active
        switch DeepSearch.mode {
        case .exact, .image, .media:
            // Defensive fallback for pre-migration preferences.
            return SemanticRanker.smart(query: q, items: scoped, embedder: embedder)
        case .tag:
            // Explicit user labels win over inferred automatic categories.
            let userTagged = store.items(withUserTag: q)
            if !userTagged.isEmpty {
                let ids = Set(userTagged.map(\.id))
                return scoped.filter { ids.contains($0.id) }
            }
            // Otherwise map the query to its nearest preset tag and intersect
            // the pre-tagged entries with the current scope.
            guard let tag = TagSpace.nearestTag(toQuery: q, embedder: embedder) else { return [] }
            let ids = Set(store.items(taggedWith: tag).map { $0.id })
            return scoped.filter { ids.contains($0.id) }
        case .neural:
            // Pure model-based semantic ranking (cosine only, no substring/tags).
            return SemanticRanker.neural(query: q, items: scoped, embedder: embedder)
        case .smart:
            // Clever hybrid: exact hits first, then blended neural + shared-tag topic.
            return SemanticRanker.smart(query: q, items: scoped, embedder: embedder)
        }
    }

    /// Fold joint text-pixel matches into a text ranking, APPENDING rather than reordering.
    ///
    /// The two scores live in different spaces and are not comparable — a 192-d OpenVision
    /// cosine and a 1024-d ogma cosine calibrate differently, which is exactly why
    /// `relevanceFloor` travels with each embedder. Interleaving them would require a
    /// fusion weight nobody has measured, and the most likely outcome of guessing one is
    /// that a mediocre pixel match outranks a correct OCR hit. That is the single most
    /// plausible way this feature ships and quietly makes search WORSE, so it does not
    /// happen here: the text ranking is preserved intact, and pixel-only matches are added
    /// underneath it.
    ///
    /// What this buys is the whole point of the model. An image with no recognised text
    /// cannot appear in the text ranking at ALL — there is nothing to match — so anything
    /// this appends is a clip that was previously unreachable by typing. On the reference
    /// store that is five clips, 28% of the images.
    private func withPixelMatches(for query: String, into ranked: [ClipItem],
                                  scoped: [ClipItem]) -> [ClipItem] {
        let matches = store.imagesMatching(query)
        guard !matches.isEmpty else { return ranked }
        // Respect the active scope (kind/pin/time/facets) — the pixel index is not a way
        // around a filter the user set.
        let allowed = Set(scoped.map(\.id))
        let already = Set(ranked.map(\.id))
        let extra = matches
            .filter { allowed.contains($0.0.id) && !already.contains($0.0.id) }
            .map(\.0)
        return ranked + extra
    }

    var searchRequestKey: String {
        let c = SearchPreferences.capabilities()
        return [query, SearchPreferences.modality().rawValue, c.imageModel.rawValue,
                "\(c.text)/\(c.images)/\(c.audio)/\(c.video)", "\(store.entitlement.isPro)",
                String(describing: activeKind), "\(pinnedOnly)", "\(timeFilter)", activeFacets.sorted().map(String.init).joined(separator: ","), activeUserTags.sorted().joined(separator: ",")].joined(separator: "|")
    }
    func scheduleMediaSearch() {
        let mode = SearchPreferences.modality(), c = SearchPreferences.capabilities()
        let scopes = c.gemmaScopes(mode: mode, pro: store.entitlement.isPro)
        guard !scopes.isEmpty else { store.mediaSearch.clearSearch(); return }
        store.mediaSearch.search(WhenToken.parse(query).rest, modalities: scopes, context: searchRequestKey)
    }
    func mediaMatch(for item: ClipItem) -> MediaSearchController.Match? {
        guard item.kind == .file, store.mediaSearch.resultContext == searchRequestKey,
              store.mediaSearch.visibleClip(item.id) != nil else { return nil }
        return store.mediaSearch.matches.first { $0.clipID == item.id }
    }
    func resultSource(_ item: ClipItem) -> String? {
        guard store.mediaSearch.resultContext == searchRequestKey,
              store.mediaSearch.visibleClip(item.id) != nil else { return nil }
        return store.mediaSearch.matches.first { $0.clipID == item.id }.map { (item.kind == .file ? "Chosen file · " : "") + $0.source }
    }
    var onOpenMediaMatch: ((MediaSearchController.Match) -> Void)?
    func activate(_ item: ClipItem, plain: Bool) {
        if let match = mediaMatch(for: item), let open = onOpenMediaMatch { open(match) }
        else { onPaste?(item, plain) }
    }
    func resetSelection() { selection = 0 }

    func applySearchModality(_ modality: SearchModality) {
        activeKind = SearchPreferences.kindFilter(afterSelecting: modality, current: activeKind)
        if modality != .images { referenceImage = nil }
        resetSelection()
    }

    // MARK: Keyboard intents

    func moveSelection(_ delta: Int) {
        let count = results.count
        guard count > 0 else { selection = 0; return }
        selection = (selection + delta + count) % count
        scrollRequest = selection
    }

    /// What a mouse click on a card means.
    enum ClickAction: Equatable { case select, paste, open }

    /// The click rule. Pure and static so it can be asserted with no window, no mouse and
    /// no running app.
    ///
    /// A FILE card never pastes on a mouse click, and that IS the design: "click again to
    /// paste" and "double-click to open" are the same two clicks, so one of them had to
    /// give. A file URL pasted anywhere but Finder or a file well arrives as junk, while
    /// "open the thing I am looking at" is what a picture of a document invites — so the
    /// mouse opens and the keyboard pastes (↩, ⌘1–9, or the context menu's Paste).
    ///
    /// `.open` additionally requires the card to be already selected, i.e. the second click
    /// must land on the card the FIRST one selected. AppKit raises `clickCount` on time and
    /// proximity, so two quick clicks on adjacent list rows can carry `clickCount == 2`;
    /// without this guard they would open a file nobody double-clicked.
    nonisolated static func clickAction(kind: ClipKind, clickCount: Int,
                                        alreadySelected: Bool) -> ClickAction {
        guard kind == .file else { return alreadySelected ? .paste : .select }
        return (clickCount >= 2 && alreadySelected) ? .open : .select
    }

    /// Select a card via mouse click — instant, no scroll animation. Clicking the
    /// already-selected card commits it (paste); for a file clip, a double-click opens it
    /// instead. See `clickAction`.
    func click(_ index: Int) {
        let count = lastClickCount
        // Consume it. A tap that arrives with no mouse-down ahead of it must read as a
        // plain single click rather than inheriting the previous one.
        lastClickCount = 1
        let r = results
        guard r.indices.contains(index) else { selection = index; return }
        let item = r[index]
        switch Self.clickAction(kind: item.kind, clickCount: count,
                                alreadySelected: selection == index) {
        case .select: selection = index
        case .paste:  activate(item, plain: false)
        case .open:   if let match = mediaMatch(for: item), let open = onOpenMediaMatch { open(match) } else { onFileVerb?(item, .open) }
        }
    }

    func commitSelection(plain: Bool = false) {
        if searchInput.submitPending() { return }
        let r = results
        guard r.indices.contains(selection) else { return }
        activate(r[selection], plain: plain)
    }

    /// Run a file verb against the selection. Returns false when the selection is not a
    /// file clip, so the key handler can hand the event back and let AppKit produce its own
    /// unavailable-beep rather than inventing one.
    @discardableResult
    func fileVerb(_ verb: FileVerb) -> Bool {
        let r = results
        guard r.indices.contains(selection), r[selection].kind == .file else { return false }
        onFileVerb?(r[selection], verb)
        return true
    }

    func copySelection() {
        let r = results
        guard r.indices.contains(selection) else { return }
        onCopy?(r[selection])
    }

    func deleteSelection() {
        let r = results
        guard r.indices.contains(selection) else { return }
        // The store already refuses while frozen, so no data is at risk — but a shortcut
        // that silently does nothing reads as a broken app. AppKit's standard "this is
        // unavailable" signal, the same one a disabled key equivalent produces. The
        // safe-mode banner is already on screen and names the reason.
        guard !store.safeMode else { NSSound.beep(); return }
        store.delete(r[selection])
        selection = min(selection, max(0, results.count - 1))
    }

    func pinSelection() {
        let r = results
        guard r.indices.contains(selection) else { return }
        store.togglePin(r[selection])
    }

    func inspect(_ item: ClipItem, focusTags: Bool = false) {
        inspectorFocusTags = focusTags
        inspectedItem = item
    }

    func inspectSelection(focusTags: Bool = false) {
        let results = results
        guard results.indices.contains(selection) else { return }
        inspect(results[selection], focusTags: focusTags)
    }

    func closeInspector() {
        inspectedItem = nil
        inspectorFocusTags = false
    }

    /// Number 1…9 quick-select.
    func quickSelect(_ n: Int, plain: Bool = false) {
        let r = results
        guard r.indices.contains(n - 1) else { return }
        activate(r[n - 1], plain: plain)
    }
}
