import SwiftUI
import AppKit
import Combine

/// Edits the same list ClipboardMonitor reads on each copy. A separate model keeps this
/// free privacy control independent of Pro and makes its persistence testable in a suite.
@MainActor
final class ExcludedAppsSettings: ObservableObject {
    static let defaultsKey = "excludedBundleIDs"
    @Published private(set) var bundleIDs: [String]
    @Published var draft = "" { didSet { validationMessage = nil } }
    @Published private(set) var validationMessage: String?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        bundleIDs = defaults.stringArray(forKey: Self.defaultsKey) ?? []
    }

    func reload() { bundleIDs = defaults.stringArray(forKey: Self.defaultsKey) ?? [] }

    @discardableResult
    func add() -> Bool {
        let id = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty else {
            validationMessage = "Enter an app’s bundle ID, such as com.example.App."
            return false
        }
        guard id.range(of: "^[A-Za-z0-9-]+(?:\\.[A-Za-z0-9-]+)*$",
                       options: .regularExpression) != nil else {
            validationMessage = "Use letters, numbers, hyphens and dots, with no spaces or empty parts."
            return false
        }
        // Preserve saved spellings, including older unusual IDs. Bundle identifiers are
        // case-insensitive, so a differently capitalised duplicate is still the same app.
        reload()
        guard !bundleIDs.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame }) else {
            validationMessage = "That app is already excluded."
            return false
        }
        bundleIDs.append(id)
        defaults.set(bundleIDs, forKey: Self.defaultsKey)
        draft = ""
        return true
    }

    func remove(_ id: String) {
        reload()
        bundleIDs.removeAll { $0.caseInsensitiveCompare(id) == .orderedSame }
        defaults.set(bundleIDs, forKey: Self.defaultsKey)
        validationMessage = nil
    }
}

/// Observable wrapper over the app's persisted settings so the in-bar settings
/// UI can bind to them with two-way bindings. Reads current values on init and
/// writes through on change.
@MainActor
final class AppSettings: ObservableObject {
    let store: ClipStore

    @Published var soundEnabled: Bool { didSet { Feedback.soundEnabled = soundEnabled } }
    @Published var soundName: String { didSet { Feedback.soundName = soundName } }
#if !APP_STORE
    @Published var pasteSoundEnabled: Bool { didSet { Feedback.pasteSoundEnabled = pasteSoundEnabled } }
    @Published var pasteSoundName: String { didSet { Feedback.pasteSoundName = pasteSoundName } }
#endif
    @Published var debugLogging: Bool { didSet { UserDefaults.standard.set(debugLogging, forKey: "debugLog") } }
    @Published var historyLimit: Int { didSet { store.historyLimit = historyLimit } }

    /// This install's entitlement, from the one object every view here already observes.
    /// Read through rather than copied, so a key pasted below changes every gated surface
    /// in the same frame.
    var entitlement: Entitlement { store.entitlement }

    /// What the user has typed into the Pro key field. Not the stored key — `verifyLicence`
    /// is what commits it, so a half-pasted key never becomes the live one.
    @Published var licenceKeyField: String = ""
    /// Set when a gated control was touched by a free build. The surfaces read it to explain
    /// the refusal instead of appearing broken — a control that silently does nothing is the
    /// exact defect `FrozenControlsTests` exists to catch, and a PAID one doing it is worse.
    /// Tagged with the surface so the explanation renders under the control that raised it.
    @Published var proPitch: ProPitch?

    func pitch(_ surface: ProSurface) -> String? {
        proPitch?.surface == surface ? proPitch?.message : nil
    }

    /// The order id of a live Pro entitlement, for the Settings section to show once verified.
    var proOrderID: String? { if case .pro(let order, _) = entitlement { return order }; return nil }
    var proIssued: Date? { if case .pro(_, let issued) = entitlement { return issued }; return nil }

    /// Why the last Verify press failed, or nil. A licence field that rejects a key without
    /// saying why sends the buyer to email; `Licence.verify` already returns the reason.
    var licenceError: String? {
        guard let verdict = licenceVerdict, case .free(let reason) = verdict else { return nil }
        return reason ?? "that field is empty"
    }

    /// Verify what is in the field and keep it only if it is real. A key that does not
    /// verify is NOT stored: storing it would make Settings show a key while the app behaves
    /// as free, which is the most confusing state a licence UI can be in.
    func verifyLicence() {
#if APP_STORE
        licenceKeyField = ""
        licenceVerdict = .free(reason: "Use App Store purchases in this edition")
#else
        let typed = licenceKeyField.trimmingCharacters(in: .whitespacesAndNewlines)
        let result = Licence.verify(typed)
        if result.isPro {
            Licence.store(typed)
            proPitch = nil
        } else {
            Licence.remove()
        }
#if CLIPHOARD_DEVICE_LICENSING_PROTOTYPE && !APP_STORE
        store.refreshDirectEntitlement()
#else
        store.entitlement = Licence.current
#endif
        licenceVerdict = result
        syncGatedSettingsToEntitlement()
#endif
    }

    func removeLicence() {
#if !APP_STORE
        Licence.remove()
        licenceKeyField = ""
        licenceVerdict = nil
#if CLIPHOARD_DEVICE_LICENSING_PROTOTYPE && !APP_STORE
        store.refreshDirectEntitlement()
#else
        store.entitlement = Licence.current
#endif
        syncGatedSettingsToEntitlement()
#endif
    }

    /// The verdict of the last Verify press, or nil if none. Separate from `entitlement` so
    /// a FAILED paste can say why ("signature does not verify") rather than silently
    /// reverting to a free build with no explanation.
    @Published var licenceVerdict: Entitlement?
#if APP_STORE || CLIPHOARD_DEVICE_LICENSING_PROTOTYPE
    private var entitlementObservation: AnyCancellable?
#endif

    /// After a licence change, bring the gated settings back in line with what the build
    /// will actually do. Only ever turns things OFF (or leaves them), never deletes. The
    /// history limit is not an entitlement setting and is never touched here.
    func syncGatedSettingsToEntitlement() {
        // A verified key turns the image features ON. 1.0.0's default was on for everyone,
        // and a buyer whose paid feature is silently off has bought a support ticket — so a
        // deliberate Verify press is allowed to override a previous off. Only a press does
        // this; nothing here runs on its own.
        if entitlement.isPro { ClipStore.setImageUnderstanding(true, entitlement: entitlement) }
        let allowed = ClipStore.imageUnderstandingAllowed(entitlement)
        if imageUnderstanding != allowed { imageUnderstanding = allowed }
        if !SearchMode.available(entitlement).contains(searchMode) { searchMode = .smart }
        if !entitlement.isPro && searchModality != .text && searchModality != .all { searchModality = .text }
    }
    @Published var launchAtLogin: Bool { didSet { LoginItem.set(launchAtLogin) } }
    @Published var activateOnSummon: Bool { didSet { UserDefaults.standard.set(activateOnSummon, forKey: "activateOnSummon") } }
    @Published var splitMultiFileCopies: Bool { didSet { FolderLoader.splitMultiFileCopies = splitMultiFileCopies } }
    /// Turning this ON schedules the pass immediately, so the setting takes effect while
    /// the user is still looking at it. Turning it OFF stops FUTURE recognition but does
    /// not erase what was already read — that is what "Forget" is for, and PRIVACY.md
    /// says so explicitly rather than letting the toggle imply more than it does.
    @Published var imageUnderstanding: Bool {
        didSet {
            ClipStore.setImageUnderstanding(imageUnderstanding, entitlement: entitlement)
            // GATE 2. The toggle is disabled for a free build, but a binding is not a
            // permission: bounce the published value back so the switch cannot sit in the
            // ON position describing work this build will not do.
            let allowed = ClipStore.imageUnderstandingAllowed(entitlement)
            if imageUnderstanding != allowed {
                proPitch = ProPitch(.imageUnderstanding,
                                    "Reading text inside your screenshots is Cliphoard Pro. "
                                    + Licence.pitch)
                imageUnderstanding = allowed
                return
            }
            if imageUnderstanding { store.scheduleImageUnderstanding() }
        }
    }
    /// See `WebPaste.isEnabled`. On by default from 1.0.0, with this toggle as the way out: it
    /// is the only feature that rewrites what another app put on the clipboard, and macOS
    /// requires taking ownership to do it. `didSet` fires only on a user change, so an
    /// untouched toggle leaves the key ABSENT (= on) and a flip to off stores an explicit
    /// false that survives upgrades.
    @Published var webSafeScreenshots: Bool {
        didSet { WebPaste.isEnabled = webSafeScreenshots }
    }
    @Published var themePreset: ThemePreset { didSet { Theme.preset = themePreset } }
    @Published var layoutMode: LayoutMode { didSet { Theme.layout = layoutMode } }
    @Published var searchTiming: SearchTiming { didSet { SearchTiming.save(searchTiming) } }
    @Published var searchModality: SearchModality { didSet {
        if searchModality != .text && searchModality != .all && !entitlement.isPro {
            searchModality = oldValue; proPitch = ProPitch(.imageSearch, "Picture, audio and video search are Cliphoard Pro. " + Licence.pitch); return
        }
        UserDefaults.standard.set(searchModality.rawValue, forKey: "searchModality"); store.mediaSearch.clearSearch()
    } }
    @Published var imageSearchModel: ImageSearchModel { didSet { UserDefaults.standard.set(imageSearchModel.rawValue, forKey: "imageSearchModel"); store.mediaSearch.clearSearch() } }
    @Published var searchTextEnabled: Bool { didSet { UserDefaults.standard.set(searchTextEnabled, forKey: "searchTextEnabled"); store.mediaSearch.clearSearch() } }
    @Published var searchImagesEnabled: Bool { didSet { UserDefaults.standard.set(searchImagesEnabled, forKey: "searchImagesEnabled"); store.mediaSearch.clearSearch() } }
    @Published var searchAudioEnabled: Bool { didSet { UserDefaults.standard.set(searchAudioEnabled, forKey: "searchAudioEnabled"); store.mediaSearch.clearSearch() } }
    @Published var searchVideoEnabled: Bool { didSet { UserDefaults.standard.set(searchVideoEnabled, forKey: "searchVideoEnabled"); store.mediaSearch.clearSearch() } }
    @Published var searchMode: SearchMode {
        didSet {
            // GATE 1. The Pro row is SHOWN (naming the limit honestly is this app's habit —
            // see `SearchMode.blurb`) and selecting it cannot take effect. Bouncing back to
            // the previous mode, rather than disabling the row, is what makes this work in
            // both pickers without relying on SwiftUI honouring `.disabled` inside a menu.
            guard SearchMode.available(entitlement).contains(searchMode) else {
                proPitch = ProPitch(.imageSearch,
                                    "Searching your pictures by describing them is Cliphoard "
                                    + "Pro. " + Licence.pitch)
                searchMode = oldValue
                return
            }
            DeepSearch.mode = searchMode
            // Semantic modes need a model; default to ogma-small if none chosen.
            if searchMode != .exact && deepSearchLevel == .off { deepSearchLevel = .normal }
        }
    }
    private var deferModelPreparation = false
    /// Search selection records intent; the in-bar consent owns acquisition and
    /// preparation. Settings retains its existing local-only preparation path.
    func selectTextModelForSearch(_ level: DeepSearchLevel) {
        guard level != deepSearchLevel else { return }
        deferModelPreparation = true
        deepSearchLevel = level
        deferModelPreparation = false
        EmbedderProvider.deferPreparation(level: level)
    }
    @Published var deepSearchLevel: DeepSearchLevel {
        didSet {
            DeepSearch.level = deepSearchLevel
            // Load the new tier's model, then re-embed all entries into its space.
            if !deferModelPreparation {
                EmbedderProvider.configureAndReindex(level: deepSearchLevel, store: store)
            }
        }
    }
    @Published var vectorDetail: VectorDetail {
        didSet {
            DeepSearch.detail = vectorDetail
            // A head switch changes the embedder signature (different vector
            // space), so reconfigure + re-embed exactly like a model change.
            EmbedderProvider.configureAndReindex(level: deepSearchLevel, store: store)
        }
    }
    @Published var activeBasket: String {
        didSet {
            // "general" = base only (no overlay); "custom" = the flat editable
            // pool; anything else = that specialist layered on General.
            TagBaskets.overlayID = (activeBasket == "general") ? nil : activeBasket
            store.rebuildTagIndex()     // synchronous: ids are derived, not stored
        }
    }

    /// Every specialist basket layered on General, in selection order. Replaces the single
    /// `activeBasket` overlay; that property is kept because "custom" still selects the flat
    /// pool as a whole basket rather than composing onto General.
    @Published var overlayBaskets: [String] {
        didSet {
            TagBaskets.overlayIDs = overlayBaskets
            store.rebuildTagIndex()
        }
    }
    @Published var assignmentThreshold: Double {
        didSet {
            TagSpace.assignmentThreshold = Float(assignmentThreshold)
            store.rebuildTagIndex()
        }
    }
    /// Custom-basket tags, one per line, for editing.
    @Published var customTagsText: String

    func applyCustomTags() {
        let tags = customTagsText
            .split(whereSeparator: { $0 == "\n" || $0 == "," })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        TagBaskets.custom = TagBasket(id: "custom", name: "Custom", tags: tags)
        if activeBasket == "custom" { store.rebuildTagIndex() }
    }

    /// Shows the user what "Forget" would actually erase, before they press it. A
    /// destructive button with no stated scope invites either paralysis or regret.
    var imageUnderstandingStatus: String {
        let n = store.recognisedImageCount
        if let progress = store.imageProgress, progress.total > 0 {
            return "Reading images… \(progress.done)/\(progress.total)"
        }
        return n == 0 ? "No text read from images yet"
                      : "Text read from \(n) image\(n == 1 ? "" : "s")"
    }

    func forgetImageUnderstanding() { store.forgetImageUnderstanding() }

    init(store: ClipStore) {
        self.store = store
        soundEnabled = Feedback.soundEnabled
        soundName = Feedback.soundName
#if !APP_STORE
        pasteSoundEnabled = Feedback.pasteSoundEnabled
        pasteSoundName = Feedback.pasteSoundName
#endif
        debugLogging = DebugLog.enabled
        historyLimit = store.historyLimit
        launchAtLogin = LoginItem.enabled
        activateOnSummon = UserDefaults.standard.bool(forKey: "activateOnSummon")
        splitMultiFileCopies = FolderLoader.splitMultiFileCopies
        // The ALLOWED value, not the stored preference: the preference defaults to ON for an
        // untouched install, and a free build showing that switch on would be describing work
        // it does not do.
        imageUnderstanding = ClipStore.imageUnderstandingAllowed(store.entitlement)
        webSafeScreenshots = WebPaste.isEnabled
        themePreset = Theme.preset
        layoutMode = Theme.layout
        searchTiming = SearchTiming.current()
        let capabilities = SearchPreferences.capabilities()
        let savedModality = SearchPreferences.modality()
        let initialModality: SearchModality = !store.entitlement.isPro && savedModality != .text && savedModality != .all ? .text : savedModality
        searchModality = initialModality
        imageSearchModel = capabilities.imageModel
        searchTextEnabled = capabilities.text; searchImagesEnabled = capabilities.images
        searchAudioEnabled = capabilities.audio; searchVideoEnabled = capabilities.video
        // Persist the legacy migration once, before the text matching style changes.
        let defaults = UserDefaults.standard
        defaults.set(initialModality.rawValue, forKey: "searchModality")
        defaults.set(capabilities.imageModel.rawValue, forKey: "imageSearchModel")
        defaults.set(capabilities.text, forKey: "searchTextEnabled")
        defaults.set(capabilities.images, forKey: "searchImagesEnabled")
        defaults.set(capabilities.audio, forKey: "searchAudioEnabled")
        defaults.set(capabilities.video, forKey: "searchVideoEnabled")
        let legacyStyle = DeepSearch.mode
        searchMode = legacyStyle == .image || legacyStyle == .media ? .smart : legacyStyle
        DeepSearch.mode = legacyStyle == .image || legacyStyle == .media ? .smart : legacyStyle
        deepSearchLevel = DeepSearch.level
        vectorDetail = DeepSearch.detail
        activeBasket = TagBaskets.overlayID ?? "general"
        overlayBaskets = TagBaskets.overlayIDs
        assignmentThreshold = Double(TagSpace.assignmentThreshold)
        customTagsText = TagBaskets.custom.tags.joined(separator: "\n")
#if !APP_STORE
        licenceKeyField = UserDefaults.standard.string(forKey: Licence.defaultsKey) ?? ""
#endif
        licenceVerdict = store.entitlement.isPro ? store.entitlement : nil
        // A persisted `.image` selection can OUTLIVE the entitlement that allowed it — a
        // removed key, a refund, a fresh free install on a defaults domain that still has the
        // old selection. Without this the app opens in a mode that is selected, cannot run,
        // and can only return an empty list — the one state both `FrozenControlsTests` and
        // `SearchMode.blurb` exist to prevent, arrived at through the paywall this time
        // rather than through a missing model.
        //
        // `DeepSearch.mode` is written EXPLICITLY, and the reason is worth recording because
        // it is the opposite of what the language rule suggests. Observers do not fire for
        // assignments during initialisation — but `searchMode` is `@Published`, a property
        // WRAPPER, and once the wrapper itself is initialised an assignment goes through its
        // setter, so `didSet` does fire and would write this through on its own. Measured,
        // not assumed: removing this line leaves the test green. It stays anyway, because the
        // persistence of a paid gate should not rest on a subtlety that vanishes the day
        // someone drops `@Published` for an `@Observable` macro.
        if !SearchMode.available(store.entitlement).contains(searchMode) {
            searchMode = .smart
            DeepSearch.mode = .smart
        }
#if APP_STORE || CLIPHOARD_DEVICE_LICENSING_PROTOTYPE
        // @Published emits before ClipStore's value changes. Reconcile on the main actor
        // afterward so the settings bindings read the actual new entitlement.
        entitlementObservation = store.$entitlement.removeDuplicates().dropFirst().sink { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let allowed = ClipStore.imageUnderstandingAllowed(self.entitlement)
                if self.imageUnderstanding != allowed { self.imageUnderstanding = allowed }
                if !SearchMode.available(self.entitlement).contains(self.searchMode) {
                    self.searchMode = .exact
                }
                if !self.entitlement.isPro && self.searchModality != .text && self.searchModality != .all { self.searchModality = .text }
                if self.entitlement.isPro { self.proPitch = nil }
                self.objectWillChange.send()
            }
        }
#endif
    }

    /// Live Accessibility-trust state. Polled while Settings is open so the
    /// "Grant…" row disappears as soon as the grant takes effect.
    @Published var axTrusted: Bool = {
#if APP_STORE
        false
#else
        AXIsProcessTrusted()
#endif
    }()
    func refreshAXTrust() {
#if !APP_STORE
        let t = AXIsProcessTrusted()
        if t != axTrusted { axTrusted = t }
#endif
    }
}

struct SettingsWindowContent: View {
    @ObservedObject var store: ClipStore
    @ObservedObject var model: PanelViewModel
    @StateObject private var settings: AppSettings

    init(store: ClipStore, model: PanelViewModel) {
        self.store = store
        self.model = model
        _settings = StateObject(wrappedValue: AppSettings(store: store))
    }

    var body: some View {
        VStack(spacing: 0) {
            SettingsView(settings: settings, store: store, model: model)
            Divider()
            HStack {
                Text("esc Close Settings")
                Spacer()
                Text("⌘Q Quit Cliphoard")
            }
            .font(.system(size: 11)).foregroundStyle(.secondary)
            .padding(.horizontal, 24).padding(.vertical, 10)
        }
        .background(Theme.barBackground())
        .tint(Theme.accent)
        .preferredColorScheme(Theme.t.scheme)
        .environment(\.colorScheme, Theme.t.scheme ?? .light)
        .fontDesign(Theme.t.fontDesign)
    }
}

/// The scrollable contents of the dedicated Settings window.
struct SettingsView: View {
    @ObservedObject private var barHeight = BarHeightSettings.shared
    @ObservedObject var settings: AppSettings
    @ObservedObject var store: ClipStore
    /// Shared modal ownership keeps the global shortcut from dismissing a file picker
    /// and returns focus to the Settings window when a system panel closes.
    var model: PanelViewModel?
    /// Owns the import scan/preview/commit flow. StateObject rather than a plain
    /// property so a preview survives the view re-rendering while the user reads it.
    @StateObject private var importModel = ImportModel()
    /// Owns the export/import flow for moving a history between Macs. StateObject for the
    /// same reason: the opened file's preview must survive a re-render while it is read.
    @StateObject private var archiveModel = ArchiveModel()
    @StateObject private var excludedApps = ExcludedAppsSettings()
    @State private var folderLoadStatus: String?
    /// Shared download and local preparation status for both distribution editions.
    @ObservedObject private var embedderState = EmbedderState.shared
#if APP_STORE
    @ObservedObject private var purchase = StorePurchase.shared
#else
    /// Live, observable Accessibility-trust state (polled).
    private var axTrusted: Bool { settings.axTrusted }
    private let axTimer = Timer.publish(every: 1.2, on: .main, in: .common).autoconnect()
#endif

    /// The Keep rows, smallest first. `0` is the unlimited sentinel `trim()` already honours.
    private let limits = GuidedSetupDraft.historyChoices

    var body: some View {
        ScrollViewReader { scroll in
        SettingsForm {
                section("General") {
                    Toggle("Launch at login", isOn: $settings.launchAtLogin)
                    HStack {
                        Text("Global shortcut").foregroundStyle(.secondary)
                        Spacer()
                        keycap("⌃⌥⌘V")
                    }
                    Toggle("Take over focus when summoned", isOn: $settings.activateOnSummon)
                    Text(settings.activateOnSummon
                         ? "On: Cliphoard becomes the active app each time you summon it. Use this only if typing doesn't reliably land in the search field — it briefly takes the menu bar from your app and makes pasting a touch slower."
                         : "Off (recommended): the bar floats over your work without taking over — your current app keeps its focus and menu bar, and pasting back is faster. Turn this on only if the search field won't accept typing on your setup.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider()
                    Toggle("Copy multiple files as separate cards", isOn: $settings.splitMultiFileCopies)
                    Text("On: copying multiple files in Finder creates one searchable, pasteable card per file (up to 256 files). Off: keeps multi-file copies together as a single grouped clip.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Text("Load folder into Cliphoard").foregroundStyle(.secondary)
                        Spacer()
                        Button("Choose Folder…") {
                            if let summary = FolderLoaderUI.pickAndLoad(store: store, model: model) {
                                folderLoadStatus = summary
                            }
                        }.controlSize(.small)
                    }
                    if let folderLoadStatus {
                        Text(folderLoadStatus)
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                    HStack {
                        Text("Quit Cliphoard").foregroundStyle(.secondary)
                        Spacer()
                        Button("Quit") { AppLifecycle.quit() }.controlSize(.small)
                    }
                }

#if !APP_STORE || LOCAL_PERFORMANCE_PRO
                section("Updates") { DirectUpdateSettingsView() }
                    .id("cliphoard-updates")
#endif

                // GATE 6. Between General and Appearance, where someone looking for "how do
                // I pay / where did my key go" will find it without scrolling past the tags.
                section("Cliphoard Pro") {
                    HStack(spacing: 6) {
                        Image(systemName: settings.entitlement.isPro ? "checkmark.seal.fill" : "lock.fill")
                            .foregroundStyle(settings.entitlement.isPro ? Color.green : Color.secondary)
                        Text(settings.entitlement.isPro
                             ? "Pro is active on this Mac"
                             : "Free build — a full clipboard manager, with no time limit")
                        Spacer()
                    }
                    if !settings.entitlement.isPro {
                        HStack {
                            Spacer()
#if APP_STORE
                            StoreProPurchaseButton()
#else
                            Button("Get Pro — \(Licence.priceLabel)") {
                                NSWorkspace.shared.open(Licence.buyURL)
                            }
#endif
                            Spacer()
                        }
                        .buttonStyle(.borderedProminent)
                        .padding(.vertical, 10)
                    }
#if APP_STORE
#if !LOCAL_PERFORMANCE_PRO
                    Text("Pro unlocks image search and text recognition with a one-time App Store purchase. Free history, text search, imports and encrypted export remain available.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Restore Purchases") { Task { await purchase.restore() } }
                            .disabled(purchase.isPresentingSystemSheet)
                        Button("Reload App Store price") { Task { await purchase.loadProduct() } }
                            .disabled(purchase.loadingProduct || purchase.isPresentingSystemSheet)
                        if purchase.isPresentingSystemSheet { ProgressView().controlSize(.small) }
                    }
                    .controlSize(.small)
#endif
                    if let message = purchase.statusMessage {
                        Text(message).font(.system(size: 11)).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
#else
                    if let order = settings.proOrderID {
                        HStack {
                            // The order id is shown ONCE VERIFIED and nowhere else: it is what
                            // the buyer quotes in an email when something goes wrong, and it is
                            // the only thing in the key worth reading back to them.
                            Text("Order \(order)"
                                 + (settings.proIssued.map {
                                     " · issued \($0.formatted(date: .abbreviated, time: .omitted))"
                                 } ?? ""))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            Spacer()
                            Button("Remove") { settings.removeLicence() }.controlSize(.small)
                        }
                    }
                    HStack {
                        TextField("CLIP1-…", text: $settings.licenceKeyField)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                        Button("Verify") { settings.verifyLicence() }
                            .controlSize(.small)
                            .disabled(settings.licenceKeyField
                                .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let error = settings.licenceError {
                        // A key that does not verify is NOT stored, so this says why rather
                        // than leaving a field full of text next to a build behaving as free.
                        Text("That key did not verify — \(error). Nothing was saved.")
                            .font(.system(size: 11)).foregroundStyle(.orange)
                    }
#if CLIPHOARD_DEVICE_LICENSING_PROTOTYPE
                    if let runtime = settings.store.deviceLicenceRuntime, runtime.isConfigured {
                        DeviceLicenceDirectSettingsView(runtime: runtime)
                    }
                    Text("Legacy CLIP1 keys remain valid offline. New purchases use an emailed setup code and approval for each Mac; an approved Mac can then use Pro offline.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
#else
                    Text("Your key is checked on this Mac, offline, against a public key "
                         + "compiled into the app. There is no licence server, no activation "
                         + "and no call of any kind — and so nothing anyone could switch off. "
                         + "Pro is \(Licence.priceLabel) once: one person, every Mac you own.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
#endif
#endif
                }
                .background {
                    if model?.requestedSettingsSection == "cliphoard-pro" && !settings.entitlement.isPro {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.accentColor.opacity(0.08))
                    }
                }
                .overlay {
                    if model?.requestedSettingsSection == "cliphoard-pro" && !settings.entitlement.isPro {
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                }
                .id("cliphoard-pro")

                section("Appearance") {
                    HStack {
                        Text("Theme")
                        Spacer()
                        Picker("", selection: $settings.themePreset) {
                            ForEach(ThemePreset.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden().frame(width: 180)
                    }
                    HStack {
                        Text("Layout")
                        Spacer()
                        Picker("", selection: $settings.layoutMode) {
                            ForEach(LayoutMode.allCases) { Text($0.title).tag($0) }
                        }
                        .labelsHidden().frame(width: 180)
                    }
                    Text(settings.layoutMode.subtitle)
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    HStack {
                        Text("Bar height")
                        Slider(value: Binding(get: { barHeight.previewHeight },
                                              set: { barHeight.setHeight($0) }),
                               in: BarHeightSettings.range, step: 10)
                            .accessibilityLabel("Bar height")
                        Text("\(Int(barHeight.previewHeight / BarHeightSettings.defaultHeight * 100))%")
                            .monospacedDigit().frame(width: 40)
                        Button("Reset") { barHeight.setHeight(BarHeightSettings.defaultHeight) }
                            .disabled(barHeight.previewHeight == BarHeightSettings.defaultHeight)
                    }
                    Text("Resize clip previews and the results area. Changes apply immediately and are saved. Extra height is limited on smaller displays; controls keep their normal size.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                section("Content analysis") {
                    ContentAnalysisOptions(analysis: store.contentAnalysis, isPro: settings.entitlement.isPro)
                }

                section("Images") {
                    HStack(spacing: 6) {
                        // UPSELL 3. Disabled rather than hidden, and badged rather than merely
                        // greyed: a switch that has vanished teaches nothing, and a greyed one
                        // with no label is a bug report.
                        Toggle("Read text in images", isOn: $settings.imageUnderstanding)
                            .disabled(!settings.entitlement.isPro)
                        if !settings.entitlement.isPro { ProBadge() }
                        Spacer()
                    }
                    if let pitch = settings.pitch(.imageUnderstanding) {
                        ProPitchCard(message: pitch)
                    }
                    // Deliberately says what it does AND what it refuses, because the
                    // difference is the whole reason this is defensible. Claims nothing
                    // the code does not deliver — the authenticator-code gap is stated in
                    // PRIVACY.md rather than glossed here.
                    Text("Reads text inside your images on this Mac so you can search "
                         + "screenshots, and finds visually similar images. Stored "
                         + "encrypted, never sent anywhere. Text that looks like a "
                         + "password, key, one-time code, card or bank detail, or a "
                         + "postal address is not stored at all.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    HStack {
                        Text(settings.imageUnderstandingStatus)
                            .font(.system(size: 11)).foregroundStyle(.secondary)
                        Spacer()
                        Button("Forget recognised text") { settings.forgetImageUnderstanding() }
                            .disabled(store.recognisedImageCount == 0 || store.safeMode)
                    }

                    Divider().padding(.vertical, 2)

                    Toggle("Make screenshots pasteable in web apps",
                           isOn: $settings.webSafeScreenshots)
                    // Says what it COSTS, not just what it does. This is the only feature
                    // that rewrites what another app put on the clipboard, and it is on by
                    // default — so the downsides go here, where the switch is, not in a footnote.
                    Text("macOS puts screenshots on the clipboard in a format browsers "
                         + "cannot read, so pasting one into Messenger, Gmail or any web "
                         + "app silently does nothing. This adds a format they understand.\n"
                         + "To do that Cliphoard has to take ownership of the clipboard and "
                         + "rewrite it — macOS offers no other way. Your screenshot is "
                         + "carried across, but apps that ask for TIFF get a standard-range "
                         + "image instead of a wide-gamut one, and the clipboard's owner "
                         + "shows as Cliphoard. If the rewrite fails the original is put "
                         + "back; if that also fails the clipboard is left empty, which is "
                         + "unlikely but possible. On by default. Turn it off and Cliphoard "
                         + "never rewrites what another app put on your clipboard.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }

                section("Sound") {
                    Toggle("Play sound on copy", isOn: $settings.soundEnabled)
                    soundPicker("Copy sound", name: $settings.soundName, enabled: settings.soundEnabled)
#if !APP_STORE
                    Toggle("Play sound when Cliphoard pastes", isOn: $settings.pasteSoundEnabled)
                    soundPicker("Paste sound", name: $settings.pasteSoundName, enabled: settings.pasteSoundEnabled)
#endif
                }

                section("Search options") {
                    Text("Choose what to search, then choose the models behind it.")
                        .foregroundStyle(.secondary)
                    Picker("Search in", selection: $settings.searchModality) {
                        ForEach([SearchModality.all, .text, .images, .audio, .video]) {
                            Text(SearchControlLabels.scope($0) +
                                 (!settings.entitlement.isPro && $0 != .text && $0 != .all ? " · Pro" : "")).tag($0)
                        }
                    }
                    Picker("Search timing", selection: $settings.searchTiming) {
                        ForEach(SearchTiming.allCases) { Text($0.title).tag($0) }
                    }
                    Text(settings.searchTiming.detail).font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("Content types in All types") {
                        Toggle("Text", isOn: $settings.searchTextEnabled)
                        Toggle("Images · Pro", isOn: $settings.searchImagesEnabled)
                            .disabled(!settings.entitlement.isPro)
                        Toggle("Audio · Pro", isOn: $settings.searchAudioEnabled)
                            .disabled(!settings.entitlement.isPro)
                        Toggle("Video · Pro", isOn: $settings.searchVideoEnabled)
                            .disabled(!settings.entitlement.isPro)
                    }
                    Text(SearchControlLabels.combinedSummary(SearchCapabilities(
                        text: settings.searchTextEnabled, images: settings.searchImagesEnabled,
                        audio: settings.searchAudioEnabled, video: settings.searchVideoEnabled,
                        imageModel: settings.imageSearchModel), pro: settings.entitlement.isPro))
                        .font(.caption).foregroundStyle(.secondary)
                    Divider()
                    Picker("Text & automatic tags", selection: Binding(
                        get: { settings.deepSearchLevel }, set: { settings.selectTextModelForSearch($0) })) {
                        ForEach(DeepSearchLevel.allCases) { Text(SearchControlLabels.textModel($0)).tag($0) }
                    }.disabled(settings.searchMode == .exact)
                    if settings.searchMode == .exact {
                        Text("Exact matching is selected. Switch to Smart in Advanced text search to use a model.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(SearchControlLabels.textDetail(settings.deepSearchLevel))
                        .font(.caption).foregroundStyle(.secondary)
                    embedderStatus
                    Divider()
                    Picker("Images · Pro", selection: $settings.imageSearchModel) {
                        ForEach(ImageSearchModel.allCases) { Text($0.title).tag($0) }
                    }.disabled(!settings.entitlement.isPro)
                    Text(SearchControlLabels.imageDetail(settings.imageSearchModel))
                        .font(.caption).foregroundStyle(.secondary)
                    if settings.entitlement.isPro && settings.imageSearchModel == .clip { imageModelStatus }
                    if !settings.entitlement.isPro {
                        Button("Explore Pro image, audio & video search") { model?.presentProSettings() }
                    }
                    if let pitch = settings.pitch(.imageSearch) { ProPitchCard(message: pitch) }
                    Button("Media setup — audio, video & Gemma pictures…") {
                        model?.requestedSettingsSection = "cliphoard-media"
                        model?.settingsFocusRequest = UUID()
                    }
                    Text("Choose files, speech transcription and video sampling in Media setup.")
                        .font(.caption).foregroundStyle(.secondary)
                    DisclosureGroup("Advanced text search") {
                        Picker("Matching", selection: $settings.searchMode) {
                            ForEach(SearchMode.allCases.filter { $0 != .image && $0 != .media }) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        Text(settings.searchMode.blurb).font(.caption).foregroundStyle(.secondary)
                        Picker("Vector detail", selection: $settings.vectorDetail) {
                            ForEach(VectorDetail.allCases) { Text($0.title).tag($0) }
                        }.disabled(settings.searchMode == .exact || !settings.deepSearchLevel.isOgma)
                        Text("Full stores 1024-dimensional Ogma vectors; Compact uses less storage. Changing a model re-indexes history after preparation.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text("Optional models download from Hugging Face only when you approve, then run on this Mac. Your clips stay local.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                .id("cliphoard-search")

                section("Video, audio & pictures — Pro") {
                    MediaSearchSettingsView(controller: store.mediaSearch, store: store,
                        showPro: { model?.presentProSettings() })
                }
                .id("cliphoard-media")

                section("Tags") {
                    HStack(alignment: .top) {
                        Text("Baskets")
                        Spacer()
                        // MULTI-SELECT. One overlay forced a false choice: a developer who
                        // also keeps receipts had to pick which half of their clipboard got
                        // classified. Dimensions merge by name, so stacking is well defined
                        // and later selections win a collision.
                        //
                        // A Menu of toggles rather than a multi-select list: the set is
                        // small, the choice is rare, and this keeps the row one line tall
                        // while showing the current selection in the label — which a list
                        // does not, once it scrolls.
                        Menu {
                            ForEach(TagBaskets.all.filter { $0.id != "general" }) { basket in
                                Toggle(isOn: Binding(
                                    get: { settings.overlayBaskets.contains(basket.id) },
                                    set: { on in
                                        var next = settings.overlayBaskets
                                        if on {
                                            if !next.contains(basket.id) { next.append(basket.id) }
                                        } else {
                                            next.removeAll { $0 == basket.id }
                                        }
                                        settings.overlayBaskets = next
                                    })) {
                                        Text(basket.name)
                                    }
                            }
                        } label: {
                            Text(settings.overlayBaskets.isEmpty
                                 ? "General only"
                                 : ([TagBaskets.general.name]
                                    + settings.overlayBaskets.compactMap { id in
                                        TagBaskets.all.first { $0.id == id }?.name
                                    }).joined(separator: " + "))
                                .lineLimit(2)
                                .multilineTextAlignment(.trailing)
                        }
                        .frame(width: 190)
                    }
                    Text(basketSummary)
                        .font(.system(size: 11)).foregroundStyle(.secondary)

                    HStack {
                        Text("Confidence floor")
                        Slider(value: $settings.assignmentThreshold, in: 0...0.8, step: 0.01)
                        Text(settings.assignmentThreshold, format: .number.precision(.fractionLength(2)))
                            .font(.system(size: 11, design: .monospaced)).frame(width: 36)
                    }
                    Text("Average automatic tags per clip: \(averageAutomaticTags, specifier: "%.1f")")
                        .font(.system(size: 11)).foregroundStyle(.secondary)

                    // The active basket's tags, in a bounded, clipped, scrollable
                    // box (a lazy grid does NOT clip, so it must live in a ScrollView
                    // with a fixed height or it overflows onto other sections). A
                    // dimensional basket groups its tags under each dimension header;
                    // a flat basket shows one flowing pool.
                    ScrollView(.vertical, showsIndicators: true) {
                        if TagBaskets.active.isDimensional {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(TagBaskets.active.dimensions.enumerated()), id: \.offset) { _, dim in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(dim.name.uppercased())
                                            .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                                        FlowLayout(spacing: 5) {
                                            ForEach(dim.tags, id: \.self) { tag in tagPill(tag) }
                                        }
                                    }
                                }
                                if !TagBaskets.active.topical.isEmpty {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("TOPICAL")
                                            .font(.system(size: 9, weight: .semibold)).foregroundStyle(.secondary)
                                        FlowLayout(spacing: 5) {
                                            ForEach(TagBaskets.active.topical, id: \.self) { tag in tagPill(tag) }
                                        }
                                    }
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                        } else {
                            FlowLayout(spacing: 5) {
                                ForEach(TagBaskets.active.tags, id: \.self) { tag in tagPill(tag) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                        }
                    }
                    .frame(height: 160)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                    if settings.activeBasket == "custom" {
                        Text("Custom tags (one per line)").font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                        TextEditor(text: $settings.customTagsText)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(height: 90)
                            .padding(4)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        HStack {
                            Spacer()
                            Button("Apply tags") { settings.applyCustomTags() }.controlSize(.small)
                        }
                    }
                }

                section("Import") {
                    ImportSection(model: importModel, store: store, panel: model)
                }

                section("AI agents") {
                    AgentWriteSection(controller: store.agentWrites, panel: model)
                }.id("agent-inbox")

                section("Move to another Mac") {
                    MoveToNewMacSection(model: archiveModel, store: store, panel: model)
                }

                section("History") {
                    HStack {
                        Text("Keep")
                        Spacer()
                        Picker("", selection: $settings.historyLimit) {
                            ForEach(limits, id: \.0) { value, label in Text(label).tag(value) }
                        }
                        .labelsHidden()
                        .frame(width: 150)
                    }
                    HStack {
                        Text("\(store.items.count) item\(store.items.count == 1 ? "" : "s") stored")
                            .foregroundStyle(.secondary).font(.system(size: 12))
                        Spacer()
                        Button("Clear Unpinned", role: .destructive) { store.clearUnpinned() }
                            .controlSize(.small)
                            .disabled(store.safeMode)   // refuses while frozen
                    }
                }

                section("Excluded apps") {
                    Text("Skip new copies while an excluded app is frontmost. Existing clips stay in your history. This control is free.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if excludedApps.bundleIDs.isEmpty {
                        Text("No apps excluded")
                            .font(.system(size: 12)).foregroundStyle(.secondary)
                    }
                    ForEach(Array(excludedApps.bundleIDs.enumerated()), id: \.offset) { _, id in
                        HStack {
                            Text(id).font(.system(size: 12, design: .monospaced))
                                .textSelection(.enabled)
                            Spacer()
                            Button("Remove") { excludedApps.remove(id) }
                                .controlSize(.small)
                                .accessibilityLabel("Remove \(id) from exclusions")
                        }
                    }
                    HStack {
                        TextField("Bundle ID, e.g. com.example.App", text: $excludedApps.draft)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .accessibilityLabel("App bundle ID to exclude")
                            .onSubmit { excludedApps.add() }
                        Button("Add") { excludedApps.add() }.controlSize(.small)
                    }
                    if let message = excludedApps.validationMessage {
                        Text(message).font(.system(size: 11)).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                section("Permissions & Advanced") {
#if APP_STORE
                    Text("Selecting a clip copies it to the clipboard. Press ⌘V in your destination app to paste. This edition does not request Accessibility access.")
                        .font(.system(size: 12)).foregroundStyle(.secondary)
#else
                    HStack {
                        Image(systemName: axTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(axTrusted ? .green : .orange)
                        Text(axTrusted ? "Accessibility granted (auto-paste enabled)"
                                        : "Accessibility needed for auto-paste")
                            .font(.system(size: 12))
                        Spacer()
                        if !axTrusted {
                            Button("Grant…") { promptAccessibility() }
                                .controlSize(.small)
                        }
                    }
                    if !axTrusted {
                        HStack {
                            Text("Already granted but still showing? macOS applies it on relaunch.")
                                .font(.system(size: 11)).foregroundStyle(.tertiary)
                            Spacer()
                            Button("Relaunch") { relaunch() }.controlSize(.small)
                        }
                    }
#endif
                    Toggle("Debug logging", isOn: $settings.debugLogging)
                }
        }
        .onAppear {
            excludedApps.reload()
            if let target = model?.requestedSettingsSection {
                DispatchQueue.main.async { scroll.scrollTo(target, anchor: .center) }
            }
        }
        .onChange(of: model?.settingsFocusRequest) { _ in
            if let target = model?.requestedSettingsSection { scroll.scrollTo(target, anchor: .center) }
        }
#if APP_STORE
        // The singleton owns the price request; closing this view must not cancel
        // a coalesced request that a storefront update is also waiting on.
        .onAppear { Task { await purchase.loadProduct() } }
#endif
#if !APP_STORE
        .onReceive(axTimer) { _ in settings.refreshAXTrust() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            settings.refreshAXTrust()
        }
#endif
        }
    }

    /// Quit and relaunch so a just-granted Accessibility permission is picked up.
    /// Quit and relaunch so a just-granted Accessibility permission is picked up.
    private func relaunch() { AppLifecycle.requestRelaunch() }

    // MARK: Building blocks

    /// Download and local preparation have distinct, cancellable states in both editions.
    @ViewBuilder
    private var embedderStatus: some View {
        VStack(alignment: .leading, spacing: 7) {
            switch embedderState.state {
            case .ready:
                Label("Ready on this Mac · works offline", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .notInstalled(let name):
                HStack {
                    Label("Download a model to enable semantic search", systemImage: "arrow.down.circle")
                    Spacer()
                    Button("Download & prepare · \(textModelSize)") { prepareTextModel() }
                }
                Text("\(name) · Hugging Face · exact search stays available while preparing.").foregroundStyle(.secondary)
            case .downloading(_, let progress):
                HStack {
                    Text("Downloading from Hugging Face…")
                    Spacer()
                    Text(min(1, max(0, progress)), format: .percent.precision(.fractionLength(0))).monospacedDigit()
                    Button("Cancel") { EmbedderProvider.cancelPreparation() }
                }
                ProgressView(value: min(1, max(0, progress)))
            case .installing:
                HStack { ProgressView().controlSize(.small); Text("Checking and preparing on this Mac…"); Spacer(); Button("Cancel") { EmbedderProvider.cancelPreparation() } }
            case .loading:
                HStack { ProgressView().controlSize(.small); Text("Opening local model…"); Spacer(); Button("Cancel") { EmbedderProvider.cancelPreparation() } }
            case .failed(_, let message):
                Label("Model couldn’t be prepared", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Text(message).foregroundStyle(.secondary)
                Button("Try again") { prepareTextModel() }
            case .fallback:
                Text("Basic matching is ready. Choose a model for semantic search.").foregroundStyle(.secondary)
            }
        }.font(.system(size: 11)).controlSize(.small)
    }
    @ViewBuilder private var imageModelStatus: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Image search · OpenVision · 32 MB").font(.headline)
            Text("An optional Hugging Face download for finding clipboard pictures by description.").foregroundStyle(.secondary)
            switch store.imageModelState {
            case .ready:
                Label("Ready on this Mac · works offline", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            case .downloading(_, let progress):
                HStack { Text("Downloading…"); Spacer(); Text(min(1, max(0, progress)), format: .percent.precision(.fractionLength(0))).monospacedDigit() }
                ProgressView(value: min(1, max(0, progress)))
            case .installing, .loading:
                HStack { ProgressView().controlSize(.small); Text("Preparing on this Mac…") }
            case .failed(_, let message):
                Text(message).foregroundStyle(.orange)
            case .notInstalled, .fallback: EmptyView()
            }
            if store.imageModelPreparing {
                Button("Cancel") { store.cancelImageModelPreparation() }
            } else if case .ready = store.imageModelState {
                EmptyView()
            } else {
                Button("Download & prepare image search") { store.prepareImageSearchModel() }
                    .disabled(!ClipStore.imageUnderstandingAllowed(store.entitlement) || store.safeMode)
            }
        }.font(.system(size: 11)).controlSize(.small)
            .padding(10).background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
    private var textModelSize: String {
        if settings.deepSearchLevel == .gemma2 { return ByteCountFormatter.string(fromByteCount: GemmaMediaAssets.byteCount, countStyle: .file) }
        guard let name = settings.deepSearchLevel.modelName, let bytes = ModelAssets.catalog[name]?.bytes else { return "—" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
    private func prepareTextModel() {
        EmbedderProvider.configureAndReindex(level: settings.deepSearchLevel, store: store, allowDownloads: true)
    }

    /// A single accent-tinted tag capsule, shared by the flat and dimensional
    /// taxonomy displays.
    private func tagPill(_ tag: String) -> some View {
        Text(tag)
            .font(.system(size: 11)).lineLimit(1).fixedSize()
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Theme.accent.opacity(0.12), in: Capsule())
            .foregroundStyle(Theme.accent)
    }

    private var averageAutomaticTags: Double {
        SettingsTagSummary.average(items: store.items, tagIndex: store.tagIndex,
                                   signature: EmbedderProvider.active.signature)
    }

    private func soundPicker(_ title: String, name: Binding<String>, enabled: Bool) -> some View {
        HStack {
            Text(title).foregroundStyle(enabled ? .primary : .secondary)
            Spacer()
            Picker(title, selection: name) {
                ForEach(Feedback.availableSounds, id: \.self) { Text($0).tag($0) }
            }
            .labelsHidden()
            .frame(width: 130)
            Button {
                Feedback.play(named: name.wrappedValue)
            } label: { Image(systemName: "play.circle") }
            .buttonStyle(.plain)
            .accessibilityLabel("Preview \(title.lowercased())")
        }
        .disabled(!enabled)
    }

    private func section<Content: View>(_ title: String,
                                       @ViewBuilder _ content: @escaping () -> Content) -> some View {
        SettingsSection(title: title, content: content)
    }

    private func keycap(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold, design: .rounded))
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color.primary.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
    }

    private func promptAccessibility() {
#if !APP_STORE
        _ = AXIsProcessTrustedWithOptions(
            [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary)
#endif
    }

    /// Describes the active vocabulary. After the Wave-4 retirement General owns
    /// no axes and no topical tail, so the old string rendered the nonsense
    /// "0 axes × 8 + 0 topical tags"; that state is now named honestly.
    private var basketSummary: String {
        let b = TagBaskets.active
        guard b.isDimensional else {
            return "\(b.tags.count) tags — clips are classified into their nearest few."
        }
        if b.tags.isEmpty {
            return "Tags come from deterministic detection only — no model-guessed labels."
        }
        if b.dimensions.isEmpty {
            return "\(b.topical.count) topical tags — weak matches stay blank."
        }
        return "\(b.dimensions.count) axes × 8 + \(b.topical.count) topical tags — weak matches stay blank."
    }

}

/// Uses the already maintained tag index. Reclassifying every vector from a SwiftUI
/// body made opening Settings and every settings update scale with model dimensions
/// times vocabulary size times history length. The denominator retains the previous
/// meaning: clips with a vector for the active model, including those with zero tags.
enum SettingsTagSummary {
    static func average(items: [ClipItem], tagIndex: [Int: [ClipItem]], signature: String) -> Double {
        let embeddedCount = items.reduce(into: 0) { count, item in
            if item.embeddings[signature] != nil { count += 1 }
        }
        guard embeddedCount > 0 else { return 0 }
        let assignments = tagIndex.values.reduce(0) { $0 + $1.count }
        return Double(assignments) / Double(embeddedCount)
    }
}

/// Separate section views are essential: a LazyVStack alone still evaluates an
/// eagerly built section's content closure in SettingsView.body.
struct SettingsSection<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title.uppercased())
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) { content() }
                .padding(12)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
        }
        .font(.system(size: 13))
    }
}

struct SettingsForm<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            LazyVStack(alignment: .leading, spacing: 16, content: content)
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
                .frame(maxWidth: 900, alignment: .leading)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
