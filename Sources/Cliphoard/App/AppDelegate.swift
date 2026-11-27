import AppKit
import SwiftUI
import Combine
import Carbon.HIToolbox
import ServiceManagement

/// Transient, observable paste-status surfaced in the bar. `AppDelegate.commit()`
/// writes to this on every pick; `ContentView` renders it. Lets a blocked paste
/// (Accessibility not granted) show a persistent, always-visible banner instead
/// of failing silently, and gives a successful paste a brief confirmation so the
/// two outcomes are distinguishable.
@MainActor
final class PasteStatus: ObservableObject {
    /// When set, the bar shows a non-modal banner prompting the user to grant
    /// Accessibility (or press ⌘V). Set on every blocked pick; never gated.
    @Published var blockedMessage: String?
    /// A message with NO action attached — currently "that file is no longer there".
    ///
    /// A separate field rather than a reuse of `blockedMessage`: that banner hard-codes an
    /// "Open Settings" button that opens Privacy → Accessibility, so a missing-file
    /// sentence in it would ship a control that does something unrelated to its message.
    @Published var noticeMessage: String?
    /// Bumped each time a paste actually fires (AX trusted) so the UI can flash a
    /// brief success confirmation.
    @Published var pasteConfirmToken: Int = 0
    /// Invoked by the banner's "Open Settings" affordance — opens the
    /// Accessibility pane (and may re-trigger the AX prompt).
    var onOpenAccessibility: (() -> Void)?
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
#if CLIPHOARD_DEVICE_LICENSING_PROTOTYPE && !APP_STORE
    private let deviceLicenceRuntime: DeviceLicenceDirectRuntime?
    override init() { deviceLicenceRuntime = nil; super.init() }
    /// Trusted composition root supplies an explicitly configured, inert runtime.
    /// No production pins/endpoints or native identity are inferred in this app.
    init(deviceLicenceRuntime: DeviceLicenceDirectRuntime) {
        self.deviceLicenceRuntime = deviceLicenceRuntime
        super.init()
    }
#endif
    private let store = ClipStore()
    private lazy var monitor = ClipboardMonitor(store: store)
    private lazy var model = PanelViewModel(store: store)
    private let pasteStatus = PasteStatus()
    private let panel = FloatingPanel()
    private let settingsWindow = SettingsWindowController()
    private var returnToHistoryAfterSettings = false
    private let inspector = InspectorWindowController()
    private let hotKey = HotKey()

    private var statusItem: NSStatusItem!
    private let statusMenu = NSMenu()
    private var captureObservation: AnyCancellable?
    private var keyMonitor: Any?
    private var agentRequestNotifications: AgentRequestNotifications?
    private var agentRequestObservation: AnyCancellable?
    private var clickMonitor: Any?

    private var previousApp: NSRunningApplication?
    private var isVisible = false
    private var isClosing = false
    #if !APP_STORE
    private var didPromptAX = false
    #endif
    private var isAskingAboutQuit = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyRequestedAppearance()
#if CLIPHOARD_DEVICE_LICENSING_PROTOTYPE && !APP_STORE
        if let deviceLicenceRuntime { store.startDeviceLicensing(deviceLicenceRuntime) }
#endif
        #if APP_STORE
        StorePurchase.shared.start(store: store)
        #endif
        setupMainMenu()
        setupStatusItem()
        setupPanel()
        setupHotKey()
        setupRemoteToggle()
        let notifications = AgentRequestNotifications()
        agentRequestNotifications = notifications
#if !APP_STORE || LOCAL_PERFORMANCE_PRO
        DirectUpdateChecker.shared.notify = { [weak notifications] release in
            await notifications?.notifyUpdate(release) ?? false
        }
        notifications.onOpenUpdate = { [weak self] in self?.openUpdateSettings() }
        DirectUpdateChecker.shared.start()
#endif
        notifications.onOpen = { [weak self] in
            guard let self, !self.store.agentWrites.pendingNotes.isEmpty else { return }
            self.model.reviewingAgentRequests = true
            self.show()
        }
        store.agentWrites.onConnectionEnabled = { [weak notifications] in notifications?.requestPermission() }
        store.agentWrites.onRequest = { [weak self, weak notifications] in
            guard let self else { return }
            self.model.reviewingAgentRequests = true
            notifications?.notify(count: self.store.agentWrites.pendingNotes.count)
        }
        agentRequestObservation = store.agentWrites.$pendingNotes.sink { [weak notifications] notes in
            if notes.isEmpty { notifications?.clear() }
        }
        // Load the on-device embedder for the saved tier; re-index if the model
        // identity changed since last launch.
        EmbedderProvider.configureAndReindex(level: DeepSearch.level, store: store)
        store.startSearchModelRestoration()
        monitor.start()
        // Note: we deliberately do NOT prompt for Accessibility on launch — that
        // nags on every start (and after every reinstall, since the code identity
        // changes). We prompt lazily the first time an auto-paste actually needs it.
        // First run only: a welcome window that explains the hotkey + the grant.
        Onboarding.showIfNeeded(store: store, onUpgrade: { [weak self] in self?.model.presentProSettings() })
    }

    func applicationDidBecomeActive(_ notification: Notification) {
#if !APP_STORE || LOCAL_PERFORMANCE_PRO
        Task { await DirectUpdateChecker.shared.check() }
#endif
        #if APP_STORE
        // Re-read StoreKit's verified on-device entitlement cache when the user returns.
        // Unlike AppStore.sync(), this does not ask them to authenticate.
        Task { await StorePurchase.shared.refreshEntitlements() }
        #endif
    }

    /// Apply an explicitly requested install appearance inside the app's own
    /// preferences domain, including its sandbox. Ordinary launches keep it.
    private func applyRequestedAppearance() {
        let arguments = CommandLine.arguments
        if let index = arguments.firstIndex(of: "--appearance"), arguments.indices.contains(index + 1),
           let preset = ThemePreset(rawValue: arguments[index + 1]) {
            Theme.preset = preset
        }
    }

    /// A Darwin notification that toggles the bar — lets scripts/tests drive it
    /// without needing the global hotkey (which requires Accessibility).
    private func setupRemoteToggle() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(center, ctx, { _, observer, _, _, _ in
            guard let observer else { return }
            let me = Unmanaged<AppDelegate>.fromOpaque(observer).takeUnretainedValue()
            DispatchQueue.main.async { me.toggle() }
        }, "io.antreas.cliphoard.toggle" as CFString, nil, .deliverImmediately)
        #if DEBUG
        // Embed self-test: logs the active embedder's vector for a fixed string
        // so it can be diffed against the Python reference. Debug-only: any
        // process could post this, so it must not exist in release builds.
        CFNotificationCenterAddObserver(center, ctx, { _, observer, _, _, _ in
            guard let observer else { return }
            let me = Unmanaged<AppDelegate>.fromOpaque(observer).takeUnretainedValue()
            DispatchQueue.main.async { me.embedSelfTest() }
        }, "io.antreas.cliphoard.embedtest" as CFString, nil, .deliverImmediately)
        // Open straight into Settings (for screenshot/testing). Debug-only.
        CFNotificationCenterAddObserver(center, ctx, { _, observer, _, _, _ in
            guard let observer else { return }
            let me = Unmanaged<AppDelegate>.fromOpaque(observer).takeUnretainedValue()
            DispatchQueue.main.async { me.openSettings() }
        }, "io.antreas.cliphoard.opensettings" as CFString, nil, .deliverImmediately)
        #endif
    }

    #if DEBUG
    private func embedSelfTest() {
        let e = EmbedderProvider.active
        let v = e.embed("the quick brown fox")
        let head = v.prefix(6).map { String(format: "%.5f", $0) }.joined(separator: ", ")
        let norm = (v.reduce(0) { $0 + $1 * $1 }).squareRoot()
        NSLog("EMBEDTEST sig=\(e.signature) dim=\(v.count) norm=\(String(format: "%.5f", norm)) head=[\(head)]")
    }
    #endif

    // MARK: Main menu

    /// An `.accessory` app displays no menu bar — but AppKit still dispatches key
    /// equivalents through `NSApp.mainMenu`, which is the only reason ⌘Q can work from the
    /// bar, the inspector, the in-bar Settings and the Onboarding window with one item.
    /// Probed on this machine: policy 1 (accessory), a posted ⌘Q fires this item, and it
    /// fires with the SwiftUI search field's field editor as first responder.
    ///
    /// The status item's own "Quit Cliphoard" carries `keyEquivalent: "q"`, but a status
    /// menu is not in the main-menu chain: that glyph was decorative until now.
    ///
    /// ONE item, deliberately. An Edit menu would put ⌘C into the main-menu chain, where it
    /// would compete with the CONDITIONAL ⌘C in `handleKey` (selected text in the search
    /// field vs. the selected clip) — a silent regression. Add nothing here.
    private func setupMainMenu() { NSApp.mainMenu = Self.makeMainMenu(target: self) }

    /// Built by a pure static so a test can assert the real menu with no running app.
    static func makeMainMenu(target: AnyObject?) -> NSMenu {
        let appMenu = NSMenu(title: "Cliphoard")
        let item = NSMenuItem(title: "Quit Cliphoard",
                              action: #selector(AppDelegate.quit), keyEquivalent: "q")
        item.keyEquivalentModifierMask = [.command]
        item.target = target
        appMenu.addItem(item)
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = appMenu           // a top-level item with no submenu never
        main.addItem(appItem)               // dispatches its key equivalent
        // `autoenablesItems` is left at its default (true) — but NOT because it protects
        // anything. The first version of this comment claimed autoenabling is what stops a
        // second ⌘Q re-entering `applicationShouldTerminate` while its confirm is on
        // screen; a verifier probed it and that is false: with autoenabling OFF the item
        // still does not fire during `NSAlert.runModal()`, and `isEnabled` reads true
        // throughout in both configurations. It is the MODAL SESSION that swallows the key
        // equivalent, not the item's enabled state. The re-entrancy guard that actually
        // matters is `isAskingAboutQuit` in `applicationShouldTerminate`.
        return main
    }

    // MARK: Status bar

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "Cliphoard")
            button.image?.isTemplate = true
            button.toolTip = "Cliphoard — click for the menu, ⌃⌥⌘V to open the bar"
        }
        statusMenu.delegate = self
        // EXPLICIT because the safe-mode disabling in `rebuildMenu` depends on it. Under
        // automatic enabling an item whose action is nil is disabled by AppKit's own rule
        // — which is why the destructive items below drop their selector rather than set
        // `isEnabled`. Probed: with autoenabling on, a manual `isEnabled = false` is
        // silently DISCARDED, because `NSMenu.update()` recomputes it before every
        // display. Turning autoenabling off would work too, but `rebuildMenu` constructs
        // its submenus fresh on every open and each would default back — one submenu added
        // later and the gate silently reverts.
        statusMenu.autoenablesItems = true
        statusItem.menu = statusMenu
        updateCaptureStatus(paused: CaptureState.shared.isPaused)
        captureObservation = CaptureState.shared.$isPaused.dropFirst().sink { [weak self] paused in
            self?.updateCaptureStatus(paused: paused)
        }
        rebuildMenu()
    }

    private func updateCaptureStatus(paused: Bool) {
        let symbol = paused ? "pause.circle" : "doc.on.clipboard"
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription:
            paused ? "Cliphoard — capture paused" : "Cliphoard")
        statusItem.button?.image?.isTemplate = true
        statusItem.button?.toolTip = paused
            ? "Cliphoard — capture paused. Open the menu to resume."
            : "Cliphoard — click for the menu, ⌃⌥⌘V to open the bar"
    }

    @objc private func toggleCapture() { CaptureState.shared.toggle() }

    /// The selector a destructive menu item should carry, or nil to let AppKit disable it.
    ///
    /// A greyed item with no explanation sends someone hunting for another way to do the
    /// thing, so the caller appends the reason to the title.
    static func destructiveAction(_ selector: Selector, enabled: Bool) -> Selector? {
        enabled ? selector : nil
    }

    /// Rebuilt every time the menu opens (via `menuNeedsUpdate`) so live state —
    /// the Accessibility grant, toggles, history count — is always current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func rebuildMenu() {
        let menu = statusMenu
        menu.removeAllItems()
        menu.addItem(withTitle: "Open Cliphoard  (⌃⌥⌘V)", action: #selector(toggle), keyEquivalent: "")
        menu.addItem(withTitle: "Load Folder…", action: #selector(loadFolderIntoCliphoard), keyEquivalent: "")
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        let captureItem = menu.addItem(withTitle: CaptureState.shared.actionTitle,
                                      action: #selector(toggleCapture), keyEquivalent: "")
        captureItem.target = self
#if !APP_STORE || LOCAL_PERFORMANCE_PRO
        menu.addItem(withTitle: DirectUpdateChecker.shared.available.map { "\($0.label) available…" }
                     ?? "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: "")
#endif
        menu.addItem(.separator())

        let limitItem = NSMenuItem(title: "History Limit", action: nil, keyEquivalent: "")
        let limitMenu = NSMenu()
        for n in [100, 200, 500, 1000, 5000, 0] {
            let it = NSMenuItem(title: n == 0 ? "Unlimited" : "\(n) items",
                                action: #selector(setLimit(_:)), keyEquivalent: "")
            it.tag = n
            it.state = (store.historyLimit == n) ? .on : .off
            limitMenu.addItem(it)
        }
        limitItem.submenu = limitMenu
        menu.addItem(limitItem)

        let launchItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.state = launchAtLoginEnabled ? .on : .off
        menu.addItem(launchItem)

        let soundItem = NSMenuItem(title: "Play Sound on Copy", action: #selector(toggleSound), keyEquivalent: "")
        soundItem.state = Feedback.soundEnabled ? .on : .off
        menu.addItem(soundItem)

        let soundChoice = NSMenuItem(title: "Copy Sound", action: nil, keyEquivalent: "")
        let soundMenu = NSMenu()
        for name in Feedback.availableSounds {
            let it = NSMenuItem(title: name, action: #selector(chooseSound(_:)), keyEquivalent: "")
            it.representedObject = name
            it.state = (Feedback.soundName == name) ? .on : .off
            soundMenu.addItem(it)
        }
        soundChoice.submenu = soundMenu
        menu.addItem(soundChoice)

        let debugItem = NSMenuItem(title: "Debug Logging", action: #selector(toggleDebug), keyEquivalent: "")
        debugItem.state = DebugLog.enabled ? .on : .off
        menu.addItem(debugItem)

        menu.addItem(.separator())
        #if !APP_STORE
        if !AXIsProcessTrusted() {
            menu.addItem(withTitle: "Grant Accessibility (for auto-paste)…",
                         action: #selector(promptAccessibility), keyEquivalent: "")
        }
        #endif
        let frozen = store.safeMode
        menu.addItem(withTitle: frozen ? "Clear Unpinned History (frozen — can’t read history)"
                                       : "Clear Unpinned History",
                     action: Self.destructiveAction(#selector(clearHistory), enabled: !frozen),
                     keyEquivalent: "")
        menu.addItem(withTitle: "Welcome to Cliphoard…", action: #selector(showWelcome), keyEquivalent: "")
        menu.addItem(withTitle: "About Cliphoard", action: #selector(about), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Cliphoard", action: #selector(quit), keyEquivalent: "q")
    }

    // MARK: Panel

    private func setupPanel() {
        model.onPaste = { [weak self] item, plain in self?.commit(item, plain: plain) }
        model.onClose = { [weak self] in self?.hide(paste: false) }
        model.searchInput.isComposing = { [weak self] in
            (self?.panel.firstResponder as? NSTextView)?.hasMarkedText() ?? false
        }
        model.onCopy = { [weak self] item in self?.copyToClipboard(item) }
        model.onFileVerb = { [weak self] item, verb in self?.perform(verb, on: item) }
        model.onLoadFolder = { [weak self] in self?.loadFolderIntoCliphoard() }
        model.onSettingsChange = { [weak self] showing in
            if showing { self?.presentSettings() } else { self?.dismissSettings() }
        }
        settingsWindow.onClose = { [weak self] in self?.model.showSettings = false }
        settingsWindow.canClose = { [weak self] in self?.canDismissSettings ?? true }
        #if APP_STORE
        // Every upsell (including one in the history bar) presents StoreKit from
        // the same regular window, never whichever short panel happens to be key.
        StorePurchase.shared.presentationWindow = { [weak self] in
            guard let self else { return nil }
            self.openSettings()
            return self.settingsWindow.window
        }
        #endif
        // StoreKit's purchase/restore sheet joins the inspector and file picker as a
        // key-window transition that must leave the underlying panel visible.
        panel.onResignKey = { [weak self] in
            guard let self, self.isVisible, !self.isClosing else { return }
            // An NSOpenPanel takes key; keep the requested picker visible underneath it.
            if self.model.isPresentingSystemPanel { return }
            if self.model.showSearchOptions { return }
            #if APP_STORE
            if StorePurchase.shared.isPresentingSystemSheet { return }
            #endif
            self.hide(paste: false, restoreFocus: false, dueToFocusLoss: true)
        }
        model.onRequestFocus = { [weak self] in
            guard let self else { return }
            if self.model.showSettings, let window = self.settingsWindow.window, window.isVisible {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                return
            }
            guard self.isVisible else { return }
            NSApp.activate(ignoringOtherApps: true)
            self.panel.makeKeyAndOrderFront(nil)
        }
        model.onSearchOptionsChange = { [weak self] showing in
            guard !showing else { return }
            // Let the popover finish returning key status before deciding whether
            // this was a close inside Cliphoard or a click into another app.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isVisible, !self.isClosing,
                      !self.model.showSearchOptions, !self.model.showSettings,
                      !self.panel.isKeyWindow else { return }
                if NSApp.isActive {
                    self.panel.makeKeyAndOrderFront(nil)
                } else {
                    self.hide(paste: false, restoreFocus: false, dueToFocusLoss: true)
                }
            }
        }
        inspector.onClose = { [weak self] in self?.model.closeInspector() }
        inspector.panel.onCancel = { [weak self] in self?.model.closeInspector() }
        model.onInspectorChange = { [weak self] item in
            guard let self else { return }
            guard let item else {
                guard self.inspector.isPresented else { return }
                self.inspector.dismiss()
                if self.isVisible, !self.isClosing { self.panel.makeKeyAndOrderFront(nil) }
                return
            }
            let view = ClipDetailView(item: item, store: self.store, focusTags: self.model.inspectorFocusTags,
                onPaste: { [model] in model.onPaste?(item, false) }, onCopy: { [model] in model.onCopy?(item) },
                onClose: { [model] in model.closeInspector() }, onInspectOther: { [model] in model.inspect($0) },
                onFileVerb: { [model] verb in model.onFileVerb?(item, verb) })
            self.inspector.present(AnyView(view), host: self.panel.frame,
                                   visible: (self.panel.screen ?? NSScreen.main)?.visibleFrame ?? .zero)
        }
        #if !APP_STORE
        pasteStatus.onOpenAccessibility = { [weak self] in self?.openAccessibilitySettings() }
        #endif
        panel.setContent { [model, store, pasteStatus] in
            ContentView(model: model, store: store, pasteStatus: pasteStatus)
        }

        // Records the click count for `PanelViewModel.click`. A local monitor runs inside
        // `NSApplication.sendEvent`, i.e. BEFORE the event reaches the window and before
        // SwiftUI's tap fires (measured), so the count is always current when the tap
        // handler reads it. The alternative — stacking `.onTapGesture(count: 2)` — makes
        // SwiftUI hold the single tap back for the double-click interval (~0.35 s,
        // measured), which would put a visible lag on selecting any card.
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.model.lastClickCount = event.clickCount
            return event
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            if self.settingsWindow.window?.isKeyWindow == true {
                return self.handleSettingsKey(event)
            }
            if self.model.showSearchOptions {
                if event.keyCode == 53 {
                    self.model.showSearchOptions = false
                    self.model.onRequestFocus?()
                    return nil
                }
                return event // native picker/checkbox keys, never history shortcuts
            }
            if event.keyCode == 53, self.inspector.panel.isKeyWindow { self.model.closeInspector(); return nil }
            guard self.panel.isKeyWindow else { return event }
            return self.handleKey(event)
        }
    }

    @objc private func toggle() {
        if model.showSettings {
            guard canDismissSettings else { return }
            returnToHistoryAfterSettings = true
            model.showSettings = false
            return
        }
        isVisible ? hide(paste: false) : show()
    }

#if !APP_STORE || LOCAL_PERFORMANCE_PRO
    private func openUpdateSettings() {
        model.requestedSettingsSection = "cliphoard-updates"
        model.settingsFocusRequest = UUID()
        openSettings()
    }
    @objc private func checkForUpdates() {
        openUpdateSettings()
        Task { await DirectUpdateChecker.shared.check(manual: true) }
    }
#endif

    @objc private func openSettings() {
        if model.showSettings { presentSettings() }
        else { model.showSettings = true }
    }

    private var canDismissSettings: Bool {
        guard !model.isPresentingSystemPanel, settingsWindow.window?.attachedSheet == nil else { return false }
        #if APP_STORE
        if StorePurchase.shared.isPresentingSystemSheet { return false }
        #endif
        return true
    }

    private func presentSettings() {
        SensitiveClipReveal.shared.lock()
        model.showSearchOptions = false
        let screen = panel.isVisible ? panel.screen : NSScreen.screens.first {
            NSMouseInRect(NSEvent.mouseLocation, $0.frame, false)
        }
        if settingsWindow.window?.contentViewController == nil {
            returnToHistoryAfterSettings = isVisible
            if !isVisible, let frontmost = NSWorkspace.shared.frontmostApplication,
               frontmost.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                previousApp = frontmost
            }
            // Set visibility before orderOut: that call can synchronously resign key.
            isVisible = false
            isClosing = false
            model.closeInspector()
            panel.suspendForSettings()
        }
        settingsWindow.present(on: screen) { [store, model] in
            SettingsWindowContent(store: store, model: model)
        }
    }

    private func dismissSettings() {
        settingsWindow.dismiss()
        if returnToHistoryAfterSettings {
            returnToHistoryAfterSettings = false
            // Refresh settings bindings without resetting the user's search or selection.
            panel.refresh()
            isVisible = true
            isClosing = false
            model.presentToken &+= 1
            panel.slideIn()
        } else {
            previousApp?.activate(options: [])
        }
    }

    private func show() {
        guard !isVisible else { return }
        // Re-evaluate the SwiftUI tree against the *current* ClipStore state on
        // every present. The panel spends almost all its life `orderOut`, where
        // an NSHostingView's observation can be coalesced/dropped; rebuilding the
        // hosting controller here guarantees the freshly-summoned bar shows the
        // newest clips without needing an app restart.
        panel.refresh()
        previousApp = NSWorkspace.shared.frontmostApplication
        model.query = ""
        model.activeKind = nil
        model.pinnedOnly = false
        model.activeUserTags = []
        model.showSettings = false
        // Clear any banner left over from a previous summon. `show()` reset every other
        // piece of per-summon state but not this one, so a failure message could surface on
        // an unrelated later open — stale state presented as if it described what the user
        // is doing right now.
        pasteStatus.blockedMessage = nil
        pasteStatus.noticeMessage = nil
        model.resetSelection()
        model.presentToken &+= 1
        isVisible = true
        isClosing = false
        // Off by default: the bar is a non-activating panel, so it can float over
        // your work and become key WITHOUT making Cliphoard the frontmost app (keeps the
        // host app's focus + menu bar, and makes paste faster — no re-activation
        // dance). The toggle exists only as a fallback if the search field doesn't
        // reliably take focus on a given setup. (Settings → General.)
        if UserDefaults.standard.bool(forKey: "activateOnSummon") {
            NSApp.activate(ignoringOtherApps: true)
        }
        panel.slideIn()
    }

    private func hide(paste: Bool, restoreFocus: Bool = true, dueToFocusLoss: Bool = false) {
        let reveal = SensitiveClipReveal.shared
        if dueToFocusLoss {
            // A system prompt or inspector can take key status while the bar is in
            // use. Ordinary focus loss may hide the bar while the timed grant runs.
            guard !reveal.isAuthenticating, model.inspectedItem == nil else { return }
        } else {
            reveal.lock()
        }
        guard isVisible, !isClosing else { return }
        isClosing = true
        model.showSearchOptions = false
        model.searchInput.reset(to: model.query)
        model.closeInspector()
        panel.slideOut { [weak self] in
            guard let self else { return }
            if paste {
                Paster.paste(into: self.previousApp)
            } else if restoreFocus {
                self.previousApp?.activate(options: [])
            }
            self.isVisible = false
            self.isClosing = false
        }
    }

    /// - Parameter plain: when `true` (Option held at commit), write the clip
    ///   as plain text only — strip the RTF representation before pasting.
    private func commit(_ item: ClipItem, plain: Bool = false) {
        guard permitSensitiveAction(item) else { return }
        // Branch on the WRITE before branching on Accessibility. They are different
        // failures and must not behave alike: a failed write means nothing happened, while
        // an untrusted-Accessibility "failure" still leaves the clip on the clipboard.
        let outcome = Paster.writeToPasteboard(item, store: store, plain: plain)
        guard outcome.succeeded else {
            // KEEP THE PANEL OPEN. The flow the user has learned is "pick -> panel vanishes
            // -> paste", so a panel that does NOT vanish is the loudest signal available,
            // and it arrives at the moment of the mistake rather than later. It also leaves
            // them in the one place where they can pick something else.
            //
            // The previous attempt at this fix set the banner and then immediately called
            // hide(), which slides the panel away over 0.2s — so the message was on screen
            // only mid-dismissal, and `show()` did not clear it, meaning it surfaced on some
            // LATER summon instead. That traded a loud data-destroying bug for a quiet
            // do-nothing one.
            pasteStatus.blockedMessage = Self.failureMessage(for: outcome)
            Feedback.playFailure()
            // Deliberately NOT: markUsed (the clip was not used), suppressOwnWrite (nothing
            // was written, and arming it would make poll() swallow the user's next real
            // copy), or hide.
            return
        }
        // Only now is the clip genuinely used, and only now is there a write to suppress.
        store.markUsed(item)
        monitor.suppressOwnWrite()
        // The clip is on the pasteboard. Only the ⌘V keystroke needs Accessibility.
        #if APP_STORE
        // The Store target intentionally has no event-injection or Accessibility request
        // path. The pasteboard write succeeded; restore the user's app and state the
        // remaining step honestly.
        let canPaste = false
        pasteStatus.blockedMessage = nil
        pasteStatus.noticeMessage = DistributionChannel.manualPasteMessage
        #else
        let canPaste = AXIsProcessTrusted()
        if canPaste {
            // Success: clear any stale guidance and flash a brief confirmation so
            // a real paste is distinguishable from a silent no-op.
            pasteStatus.blockedMessage = nil
            pasteStatus.pasteConfirmToken &+= 1
        }
        else {
            // Blocked: the keystroke can't fire. Surface a persistent, non-modal
            // banner on EVERY blocked pick (not gated by didPromptAX) so the user
            // always gets feedback. Keep the SYSTEM prompt one-shot to avoid OS
            // nagging.
            pasteStatus.blockedMessage =
                "Copied to clipboard — grant Accessibility to auto-paste, or press ⌘V"
            if !didPromptAX {
                didPromptAX = true
                promptAccessibility()
            }
        }
        #endif
        hide(paste: canPaste)
    }

    /// What to tell the user about a failed pick — and crucially, whether their clipboard
    /// survived. AppKit requires `clearContents()` before a type can be declared, so a write
    /// that fails AT THE PASTEBOARD has already emptied it; one that fails while loading the
    /// payload never touched it. Promising "unchanged" in the first case would be a lie.
    static func failureMessage(for outcome: Paster.WriteOutcome) -> String {
        switch outcome {
        case .wrote:
            return ""
        case .payloadUnreadable:
            return "Couldn't read that clip's data — your clipboard is unchanged. "
                 + "Pick another clip or press Esc."
        case .pasteboardRefused:
            return "The system clipboard refused that clip. Pick another clip or press Esc."
        }
    }

    /// Copy a clip onto the system clipboard without pasting, then dismiss so the
    /// chosen clip is ready to paste manually elsewhere.
    private func copyToClipboard(_ item: ClipItem) {
        guard permitSensitiveAction(item) else { return }
        let outcome = Paster.writeToPasteboard(item, store: store)
        guard outcome.succeeded else {
            // See `commit`: nothing was written, so stay open and say so.
            pasteStatus.blockedMessage = Self.failureMessage(for: outcome)
            Feedback.playFailure()
            return
        }
        store.markUsed(item)
        monitor.suppressOwnWrite()
        Feedback.playCapture()
        hide(paste: false)
    }

    // MARK: Files

    private func permitSensitiveAction(_ item: ClipItem) -> Bool {
        guard SensitiveClipReveal.shared.isConcealed(item) else { return true }
        model.inspect(item)
        return false
    }

    private func perform(_ verb: FileVerb, on item: ClipItem) {
        guard permitSensitiveAction(item) else { return }
        switch verb {
        case .open:     openInWorkspace(item, reveal: false)
        case .reveal:   openInWorkspace(item, reveal: true)
        case .copyPath: copyPath(item)
        }
    }

    /// Open the file, or reveal it in Finder.
    ///
    /// ORDER IS LOAD-BEARING, both halves. HIDE FIRST: `hide` sets `isClosing` synchronously
    /// and `panel.onResignKey` guards on it, so the resign that Preview's activation causes
    /// is swallowed instead of firing a second dismissal. And `restoreFocus: false`: the
    /// ordinary `hide(paste: false)` re-activates the app the user came FROM, which for an
    /// already-running Preview would raise it back over the document 0.2 s after we opened
    /// it — the same defect from the other direction.
    private func openInWorkspace(_ item: ClipItem, reveal: Bool) {
        guard let path = item.filePath,
              FileClipAction.unavailableReason(path: path) == nil else {
            // Keep the bar UP and say why — the rule `commit` follows for a failed write.
            // The notice renders inside the bar, so hiding would show it for the 0.2 s of
            // the slide-out and no longer.
            pasteStatus.noticeMessage = FileClipAction.missingMessage(path: item.filePath)
            Feedback.playFailure()
            return
        }
        let url = URL(fileURLWithPath: path)
        store.markUsed(item)
        hide(paste: false, restoreFocus: false)
        if reveal {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else if !NSWorkspace.shared.open(url) {
            // The existence check above is a moment old and the file can go between the
            // two. The bar is already sliding out, so there is nowhere left to render a
            // sentence: the sound is the honest remaining signal, and the pre-check is what
            // makes this near-unreachable.
            Feedback.playFailure()
        }
    }

    /// Copy a file clip's PATH as plain text — Finder's own ⌥⌘C ("Copy as Pathname").
    /// Stays available when the file is missing; see `FileVerb.needsFile`.
    ///
    /// A deliberate mirror of `copyToClipboard`: same order, same guards, same suppression.
    /// `monitor.suppressOwnWrite()` must stay AFTER the write and behind the success guard —
    /// it records the actual post-write `changeCount`, and without it `poll()` captures
    /// Cliphoard's own write straight back as a new text clip of the path.
    @objc private func loadFolderIntoCliphoard() {
        guard let summary = FolderLoaderUI.pickAndLoad(store: store, model: model) else { return }
        if !isVisible { show() }
        pasteStatus.noticeMessage = summary
    }

    private func copyPath(_ item: ClipItem) {
        let paths = item.filePaths
        let pathText = paths.count > 1 ? paths.joined(separator: "\n") : (item.filePath ?? "")
        guard !pathText.isEmpty else {
            pasteStatus.noticeMessage = FileClipAction.missingMessage(path: item.filePath)
            Feedback.playFailure()
            return
        }
        let outcome = Paster.writePath(pathText)
        guard outcome.succeeded else {
            // See `commit`: nothing was written, so stay open and say so.
            pasteStatus.blockedMessage = Self.failureMessage(for: outcome)
            Feedback.playFailure()
            return
        }
        store.markUsed(item)
        monitor.suppressOwnWrite()
        Feedback.playCapture()
        hide(paste: false)
    }

    // MARK: Keyboard

    private func handleSettingsKey(_ event: NSEvent) -> NSEvent? {
        let cmd = event.modifierFlags.contains(.command)
        if Int(event.keyCode) == kVK_Escape || (cmd && Int(event.keyCode) == kVK_ANSI_W) {
            guard canDismissSettings else { return event }
            model.showSettings = false
            return nil
        }
        // This accessory app has no Edit menu. Keep native text editing working
        // here without allowing history's copy/paste/arrow shortcuts into the form.
        guard cmd, let editor = settingsWindow.window?.firstResponder as? NSTextView else { return event }
        switch Int(event.keyCode) {
        case kVK_ANSI_A: editor.selectAll(nil)
        case kVK_ANSI_C: editor.copy(nil)
        case kVK_ANSI_V: editor.paste(nil)
        case kVK_ANSI_X: editor.cut(nil)
        default: return event
        }
        return nil
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        // The approval queue replaces the history viewport. Never apply history
        // shortcuts to an invisible selection. This accessory app has no Edit
        // menu, so focused text still needs explicit command-key routing.
        if model.isReviewingAgentRequests {
            if Int(event.keyCode) == kVK_Escape { hide(paste: false); return nil }
            if Self.routeAgentReviewTextKey(event, editor: panel.firstResponder as? NSTextView) { return nil }
            return event
        }
        let cmd = event.modifierFlags.contains(.command)
        let control = event.modifierFlags.contains(.control)
        // Holding Option at commit time requests "paste as plain text" — the
        // clip is written without its RTF representation (⌥↩ or ⌥+⌘1–9).
        let plain = event.modifierFlags.contains(.option)

        switch Int(event.keyCode) {
        case kVK_Escape:
            hide(paste: false); return nil
        // Layout-agnostic: Up/Left = previous, Down/Right = next, so arrows work
        // for both the horizontal strip and the vertical list/spotlight layouts.
        case kVK_LeftArrow, kVK_UpArrow:
            model.moveSelection(-1); return nil
        case kVK_RightArrow, kVK_DownArrow:
            model.moveSelection(1); return nil
        case kVK_Return, kVK_ANSI_KeypadEnter:
            // Holding Return after submitting a draft must not paste on repeat.
            guard !event.isARepeat else { return nil }
            // Let an input method finish composing before interpreting Return
            // as search or paste.
            if let editor = panel.firstResponder as? NSTextView, editor.hasMarkedText() { return event }
            if cmd { model.inspectSelection(); return nil }
            model.commitSelection(plain: plain); return nil
        // Standard text-editing keys: a menu-bar-less agent app has no Edit
        // menu, so ⌘A/⌘V/⌘X never resolve to a key equivalent and just beep.
        // Route them straight to the focused field editor (the search field).
        case kVK_ANSI_A where cmd:
            // Select the whole query — for a quick delete or copy.
            if let editor = panel.firstResponder as? NSTextView {
                editor.selectAll(nil); return nil
            }
            return event
        case kVK_ANSI_V where cmd:
            if let editor = panel.firstResponder as? NSTextView {
                editor.paste(nil); return nil
            }
            return event
        case kVK_ANSI_X where cmd:
            if let editor = panel.firstResponder as? NSTextView,
               editor.selectedRange().length > 0 {
                editor.cut(nil); return nil
            }
            return event
        case kVK_ANSI_C where cmd || control:
            // With text selected in the search field, ⌘C copies THAT (standard field
            // behavior — pairs with ⌘A); otherwise it copies the selected clip. ⌃C always
            // means the clip.
            if cmd, let editor = panel.firstResponder as? NSTextView,
               editor.selectedRange().length > 0 {
                editor.copy(nil); return nil
            }
            // ⌥⌘C is COPY PATH. It used to fall into the clip-copy branch below, because
            // this case never excluded extra modifiers — so the chord was not free, it was
            // silently doing something else. Non-file clips keep exactly that behaviour via
            // the fallback: a chord that silently does nothing reads as a broken app.
            if cmd, plain {
                if !model.fileVerb(.copyPath) { model.copySelection() }
                return nil
            }
            model.copySelection(); return nil
        case kVK_Delete where cmd:
            model.deleteSelection(); return nil
        case kVK_ANSI_O where cmd:
            // Only intercept when it can do something; otherwise hand the event back and
            // let AppKit produce its own unavailable beep rather than inventing one.
            return model.fileVerb(.open) ? nil : event
        case kVK_ANSI_P where cmd:
            model.pinSelection(); return nil
        default:
            if cmd, let digit = digit(for: Int(event.keyCode)) {
                model.quickSelect(digit, plain: plain); return nil
            }
            return event
        }
    }

    /// Review mode must never fall back from an editor command to a history action.
    static func routeAgentReviewTextKey(_ event: NSEvent, editor: NSTextView?) -> Bool {
        guard event.modifierFlags.contains(.command), let editor else { return false }
        switch Int(event.keyCode) {
        case kVK_ANSI_A: editor.selectAll(nil)
        case kVK_ANSI_V: editor.paste(nil)
        case kVK_ANSI_C where editor.selectedRange().length > 0: editor.copy(nil)
        case kVK_ANSI_X where editor.selectedRange().length > 0: editor.cut(nil)
        default: return false
        }
        return true
    }

    private func digit(for keyCode: Int) -> Int? {
        let map: [Int: Int] = [
            kVK_ANSI_1: 1, kVK_ANSI_2: 2, kVK_ANSI_3: 3, kVK_ANSI_4: 4, kVK_ANSI_5: 5,
            kVK_ANSI_6: 6, kVK_ANSI_7: 7, kVK_ANSI_8: 8, kVK_ANSI_9: 9
        ]
        return map[keyCode]
    }

    // MARK: Hotkey

    private func setupHotKey() {
        hotKey.onPressed = { [weak self] in self?.toggle() }
        // ⌃⌥⌘V — Control + Option + Command + V.
        hotKey.register(keyCode: UInt32(kVK_ANSI_V),
                        modifiers: UInt32(controlKey | optionKey | cmdKey))
    }

    // MARK: Menu actions

    @objc private func setLimit(_ sender: NSMenuItem) {
        store.historyLimit = sender.tag
        rebuildMenu()
    }

    @objc private func clearHistory() {
        store.clearUnpinned()
    }

    @objc private func toggleSound() {
        Feedback.soundEnabled.toggle()
        if Feedback.soundEnabled { Feedback.playCapture() }
        rebuildMenu()
    }

    @objc private func chooseSound(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        Feedback.soundName = name
        Feedback.soundEnabled = true
        Feedback.play(named: name) // preview the choice
        rebuildMenu()
    }

    @objc private func toggleDebug() {
        UserDefaults.standard.set(!DebugLog.enabled, forKey: "debugLog")
        rebuildMenu()
    }

    @objc private func toggleLaunchAtLogin() {
        LoginItem.set(!LoginItem.enabled)
        rebuildMenu()
    }

    private var launchAtLoginEnabled: Bool { LoginItem.enabled }

    @objc private func about() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Cliphoard"
        alert.informativeText = "A floating clipboard manager for macOS.\n\nPress ⌃⌥⌘V anywhere to summon your clipboard history.\n\nOn-device models: open-ogma-micro and open-ogma-small (axiotic) are MIT-licensed, distilled from BAAI bge-small/large-en-v1.5 (MIT); all-MiniLM-L6-v2 (sentence-transformers) is Apache-2.0."
        alert.alertStyle = .informational
        alert.runModal()
    }

    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Leaving

    /// The warning, or nil when there is nothing at risk and the app must quit without a
    /// question. Pure, because an `NSAlert` cannot be driven headlessly and the COUNT is
    /// the whole point — "some clips may be lost" is the sentence people click past.
    ///
    /// Keys on the count alone: `unsavedClipCount` is incremented at exactly one site, the
    /// safe-mode arm of `ClipStore.add`, and `safeMode` never clears — so `count > 0`
    /// already means "frozen, with clips that only exist in this process". A healthy store
    /// therefore never asks, which is what keeps `Scripts/deploy-local.sh` (osascript quit,
    /// 5s, pkill) and every ordinary quit dialog-free.
    static func unsavedQuitPrompt(count: Int, relaunching: Bool)
        -> (title: String, body: String, confirm: String)? {
        guard count > 0 else { return nil }
        let clips = count == 1 ? "1 clip" : "\(count) clips"
        let verb = relaunching ? "Relaunch" : "Quit"
        return (title: "\(verb) without saving \(clips)?",
                body: "Cliphoard couldn't unlock its encryption key when it started, so \(clips) "
                    + "copied since then \(count == 1 ? "is" : "are") held in memory only — never "
                    + "written to disk, because a row sealed with a key this process cannot "
                    + "store would be unreadable forever. Your existing history is untouched.\n\n"
                    + "Cancel, paste anything you still need somewhere safe, then quit again.",
                confirm: "\(verb) Anyway")
    }

    /// EVERY exit passes here: ⌘Q, the status item, the banner's buttons, Settings, and
    /// `osascript … to quit`. A confirm bolted onto one call site would miss the others.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let prompt = Self.unsavedQuitPrompt(count: store.unsavedClipCount,
                                                  relaunching: AppLifecycle.relaunchRequested)
        else { return .terminateNow }
        // An Apple Event (osascript / deploy-local.sh) IS still dispatched during a modal
        // loop and would stack a second alert behind the first. ⌘Q cannot do this — a modal
        // session swallows main-menu key equivalents (probed; it is the session, not the
        // item's enabled state) — but the cheapest guard covers the path that can.
        guard !isAskingAboutQuit else { return .terminateCancel }
        isAskingAboutQuit = true

        // `NSAlert.runModal()` OVERWRITES its window's level with `.modalPanel` (8).
        // Probed: setting `alert.window.level` to `.popUpMenu` (101) or `.mainMenu + 3`
        // before `runModal` does NOT survive — CGWindowList reports the alert at layer 8
        // with the bar at 25 in front of it, so the user presses quit and watches nothing
        // happen. Lower OUR windows for the duration instead: deterministic, synchronous,
        // no timer, and restored on every path by the defer.
        let barLevel = panel.level
        let inspectorLevel = inspector.panel.level
        panel.level = .normal
        inspector.panel.level = .normal
        // The alert takes key, and `onResignKey` hides the bar — mid-question. This is the
        // existing, named flag for "we put this window here on the user's behalf".
        model.isPresentingSystemPanel = true
        defer {
            panel.level = barLevel
            inspector.panel.level = inspectorLevel
            model.isPresentingSystemPanel = false
            isAskingAboutQuit = false
        }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = prompt.title
        alert.informativeText = prompt.body
        alert.addButton(withTitle: prompt.confirm)   // .alertFirstButtonReturn
        alert.addButton(withTitle: "Cancel")
        // Return must not be the button that loses data.
        alert.buttons[0].keyEquivalent = ""
        alert.buttons[1].keyEquivalent = "\r"
        guard alert.runModal() == .alertFirstButtonReturn else {
            AppLifecycle.cancelRelaunch()   // a cancelled relaunch must not relaunch
            return .terminateCancel
        }
        return .terminateNow
    }

    /// Only reached once termination is APPROVED, which is what makes "Relaunch" safe to
    /// cancel.
    func applicationWillTerminate(_ notification: Notification) {
        store.agentWrites.disconnect()
        SensitiveClipReveal.shared.lock()
#if CLIPHOARD_DEVICE_LICENSING_PROTOTYPE && !APP_STORE
        deviceLicenceRuntime?.stop()
#endif
        AppLifecycle.performRelaunchIfRequested()
    }

    @objc private func showWelcome() { Onboarding.present(store: store, onUpgrade: { [weak self] in self?.model.presentProSettings() }) }

    // MARK: Accessibility

    #if !APP_STORE
    @objc private func promptAccessibility() {
        _ = AXIsProcessTrustedWithOptions(
            [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary)
    }

    /// Open the Accessibility privacy pane in System Settings, and also fire the
    /// AX prompt so the user can grant the right then and there. Driven by the
    /// in-bar banner's "Open Settings" affordance.
    private func openAccessibilitySettings() {
        promptAccessibility()
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }
    #endif
}
