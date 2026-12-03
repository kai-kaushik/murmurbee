import AppKit
import AVFoundation
import ApplicationServices
import Sparkle
import SwiftUI
import OSLog

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let captureLogger = Logger(subsystem: "com.murmurbee.app", category: "CaptureTiming")
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    /// Sparkle: checks murmurbee.com/appcast.xml in the background and offers signed updates (see Updates).
    private var updater: SPUStandardUpdaterController { Updates.controller }
    private let settings = Settings.shared
    private let permissions = Permissions()
    private let windows = WindowManager()
    private let hotkey = Hotkey()
    private let recorder = Recorder()
    private let transcriber = Transcriber()
    private let cleaner = Cleaner()
    private let inserter = Inserter()
    private let store = Store()
    private let pill = PillWindow()
    private let hub = HubModel()
    private let tour = TourModel()

    private var ready = false
    private var status = "Loading models…"
    private var session: Session?
    private var context = ContextSnapshot()
    private var recent: [(text: String, ms: Double)] = []

    /// Hold-to-talk plus hands-free (double-tap to start, tap to finish).
    private enum KeyState { case idle, holding(Date), tapPending, latched, ignoreUp }
    private var keyState = KeyState.idle

    /// The best cleanup model installed (see ModelStore), for the command-line modes.
    static var modelDir: URL? { ModelStore.best() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem.autosaveName = "MurmurBeeStatusItem"  // remembers its spot if you ⌘-drag it
        _ = updater  // start the update checks
        settings.defaultLaunchAtLogin()
        if let app = NSApp as? MurmurBeeApplication {
            app.closeSheets = { [hub] in hub.settingsPane = nil; hub.feedbackOpen = false }
            app.routeQuitEvents()
        }
        statusItem.button?.image = Brand.menuBarIcon ?? NSImage(systemSymbolName: "waveform", accessibilityDescription: "MurmurBee")
        rebuildMenu()

        pill.configure(edge: settings.barEdge, showWhenIdle: settings.showBarWhenIdle,
                       keyName: settings.holdKey.short)
        pill.onClick = { [weak self] in self?.pillClicked() }
        pill.onEdgeChanged = { [weak self] edge in self?.settings.barEdge = edge }
        settings.onBarChange = { [weak self] in
            guard let self else { return }
            self.pill.configure(edge: self.settings.barEdge, showWhenIdle: self.settings.showBarWhenIdle,
                                keyName: self.settings.holdKey.short)
        }

        hotkey.onDown = { [weak self] in self?.keyDown() }
        hotkey.onUp = { [weak self] in self?.keyUp() }
        hotkey.onCancel = { [weak self] in self?.cancel() }
        hotkey.onEscape = { [weak self] in if self?.session != nil { self?.cancel() } }
        startHotkey()

        // Keep permission state fresh for the menu and windows.
        Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPermissions() }
        }
        refreshPermissions()
        NSApp.mainMenu = mainMenu()
        Theme.applySaved()
        WisprImporter.shared.store = store
        PersonalTrainer.shared.store = store
        PersonalTrainer.shared.userName = settings.signName.isEmpty ? NSFullUserName() : settings.signName
        PersonalTrainer.shared.refresh()
        WeeklyTotals.start(store: store)
        let meetings = MeetingController.shared
        meetings.microphone = { [settings] in settings.microphone }
        meetings.openMeetings = { [weak self] in self?.showHub(.meetings) }
        meetings.flash = { [weak self] in self?.pill.flash($0) }
        meetings.onChange = { [weak self] in self?.rebuildMenu() }
        meetings.start(store: store)
        // A newly trained personal model goes live straight away.
        NotificationCenter.default.addObserver(forName: .personalModelInstalled, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let dir = ModelStore.best() else { return }
                Task {
                    try? await self.cleaner.load(from: dir)
                    self.permissions.modelStatus = "Ready (\(await self.cleaner.origin))"
                }
            }
        }
        NotificationCenter.default.addObserver(forName: .historyChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { PersonalTrainer.shared.refresh() }
        }
        // Setup comes back after any restart (ours or macOS's "Quit & Reopen") until it's genuinely finished,
        // and the first launch where everything works says so (with confetti). Otherwise the main window opens,
        // unless macOS started us at login.
        let d = UserDefaults.standard
        let allSet = permissions.allGranted && hotkey.isListening
        if !settings.onboarded || !permissions.allGranted || d.bool(forKey: "resumeSetup") || (allSet && !d.bool(forKey: "setupCelebrated")) {
            d.set(false, forKey: "resumeSetup")
            showSetup(celebrate: allSet)
        } else if !launchedAtLogin {
            showHub(.history)
        }

        Task { await loadModels() }
    }

    /// Speech model first (FluidAudio fetches it on first run), then the cleanup model: the best one installed,
    /// or the general one downloaded on first run. Without a cleanup model, dictation still works with the raw transcript.
    private func loadModels() async {
        let t = Date()
        do {
            permissions.modelStatus = "Loading speech model…"
            try await transcriber.load { line in
                Task { @MainActor [weak self] in self?.permissions.modelStatus = line }
            }
        } catch {
            status = "Speech model failed to load: \(error.localizedDescription)"
            permissions.modelStatus = status
            rebuildMenu()
            return
        }
        do {
            var dir = ModelStore.best()
            if dir == nil {
                permissions.modelStatus = "Downloading cleanup model…"
                dir = try await ModelStore.download(ModelStore.general) { p in
                    Task { @MainActor [weak self] in
                        self?.permissions.modelStatus = String(format: "Downloading cleanup model… %.0f%%", p * 100)
                    }
                }
            }
            permissions.modelStatus = "Loading cleanup model…"
            try await cleaner.load(from: dir!)
            permissions.modelStatus = "Ready (\(await cleaner.origin))"
        } catch {
            permissions.modelStatus = "Ready without cleanup: \(error.localizedDescription)"
        }
        ready = true
        status = String(format: "Ready · models loaded in %.0fs", Date().timeIntervalSince(t))
        permissions.modelsReady = true
        if permissions.allGranted && hotkey.isListening {
            pill.flash("MurmurBee ready · hold \(settings.holdKey.rawValue)", seconds: 3)
        }
        rebuildMenu()
    }

    /// Clicking the Dock icon (or opening the app again) brings up the main window.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showHub(.history) }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) { MeetingController.shared.stopForQuit() }

    /// Closing the window keeps MurmurBee listening in the menu bar; quit from the Dock or menu.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    private var launchedAtLogin: Bool {
        let event = NSAppleEventManager.shared().currentAppleEvent
        return event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    // MARK: Keys

    private func keyDown() {
        Self.captureLogger.info("Hold key received on main thread")
        tour.keyHeld = true
        switch keyState {
        case .idle:
            let pressed = Date()
            if begin() { keyState = .holding(pressed) }
        case .tapPending:  // second tap of a double-tap: keep recording without holding
            keyState = .latched
            if tour.handsFree == .waiting { tour.handsFree = .talking }
            briefHint("Tap \(settings.holdKey.rawValue) to finish")
        case .latched:
            keyState = .ignoreUp
            finish()
        case .holding, .ignoreUp:
            break
        }
    }

    private func keyUp() {
        tour.keyHeld = false
        switch keyState {
        case .holding(let since):
            if settings.handsFree && Date().timeIntervalSince(since) < 0.3 {
                keyState = .tapPending  // maybe the first tap of a double-tap
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(400))
                    if case .tapPending = keyState { cancel() }  // just a stray tap
                }
            } else {
                keyState = .idle
                finish()
            }
        case .ignoreUp:
            keyState = .idle
        default:
            break
        }
    }

    /// How to finish a hands-free dictation, shown for a moment; then the bar goes back to the plain waveform.
    private func briefHint(_ text: String) {
        pill.model.hint = text
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            if pill.model.hint == text { pill.model.hint = nil }
        }
    }

    /// Clicking the bar starts a hands-free dictation; clicking again finishes it.
    private func pillClicked() {
        switch keyState {
        case .idle where session == nil:
            if begin() {
                keyState = .latched
                if tour.handsFree == .waiting { tour.handsFree = .talking }
                briefHint("Click to finish")
            }
        case .latched:
            keyState = .idle
            finish()
        default:
            break
        }
    }

    // MARK: Dictation

    private func begin() -> Bool {
        guard ready, session == nil else {
            if !ready { pill.flash("Still loading models…") }
            return false
        }
        let contextStarted = ProcessInfo.processInfo.systemUptime
        context = ContextSnapshot.capture()
        let contextMs = (ProcessInfo.processInfo.systemUptime - contextStarted) * 1000
        Self.captureLogger.info("Context captured in \(contextMs, privacy: .public) ms")
        if context.captureUnavailable { pill.flash("Input field is not responding; try again"); return false }
        if context.isSecureField { pill.flash("Password field, not recording"); return false }
        let s = Session(recorder: recorder, transcriber: transcriber, cleaner: cleaner,
                        context: context, cleanupOn: settings.cleanupOn)
        s.onLevel = { [weak self] in self?.pill.model.level = $0 }
        s.onCaptureStatus = { [weak self, weak s] status in
            guard let self, let s, self.session === s else { return }
            switch status {
            case .idle: break
            case .starting:
                self.pill.show(.starting)
            case .recording:
                self.pill.show(.listening)
                Sounds.play(.start)
            case .failed(let message):
                self.cancel()
                self.pill.flash(message)
            }
        }
        let pid = context.pid
        s.screenNames = Task.detached { Vocabulary.screenNames(pid: pid) }
        do {
            try s.start(microphone: settings.microphone)
            session = s
            PersonalTrainer.setPaused(true)  // personal training waits while you dictate
            Dictation.active.set(true)       // and so do meeting notes being written
            pill.model.hint = nil
            pill.show(.starting)
            return true
        } catch {
            pill.flash("Microphone unavailable")
            return false
        }
    }

    private func finish() {
        guard let s = session else { return }
        session = nil
        let released = Date()
        pill.show(.finishing)
        Sounds.play(.stop)
        Task {
            defer { PersonalTrainer.setPaused(false); Dictation.active.set(false) }
            let r = await s.finish()
            guard !r.cleaned.isEmpty else { pill.flash("No speech heard"); return }
            pill.show(.idle)
            let ctx = context
            // Security: never paste a line break into a terminal, where it would run whatever text came before it.
            // Code editors too, because they host integrated terminals and REPLs.
            var text = r.cleaned
            if Self.terminals.contains(ctx.bundleId) || ctx.appType == "code editor" {
                text = text.components(separatedBy: .newlines).filter { !$0.isEmpty }.joined(separator: " ")
            }
            // Latency is release → ⌘V sent; verification happens after, off the critical path.
            let totalMs = Date().timeIntervalSince(released) * 1000
            inserter.insert(text) { [weak self] outcome in
                self?.record(r, context: ctx, totalMs: totalMs, outcome: outcome)
            }
            recent.insert((r.cleaned, totalMs), at: 0)
            recent = Array(recent.prefix(20))
            rebuildMenu()
        }
    }

    private func cancel() {
        if session != nil { Sounds.play(.cancel) }
        session?.cancel()
        session = nil
        PersonalTrainer.setPaused(false)
        Dictation.active.set(false)
        keyState = .idle
        pill.show(.idle)
        tour.keyHeld = false
        if tour.handsFree == .talking { tour.handsFree = .waiting }
    }

    static let terminals: Set<String> = ["com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable",
                                         "com.mitchellh.ghostty", "org.alacritty", "net.kovidgoyal.kitty",
                                         "com.github.wez.wezterm"]

    /// Only the text around our paste is ever stored, never a whole field: in a terminal or a long document the
    /// field holds far more than what was dictated (scrollback, secrets, the rest of the document).
    static func around(_ field: String?, _ inserted: String, radius: Int = 300) -> String? {
        guard let field else { return nil }
        guard let r = field.range(of: inserted, options: .backwards) else { return String(field.suffix(radius * 2)) }
        let start = field.index(r.lowerBound, offsetBy: -radius, limitedBy: field.startIndex) ?? field.startIndex
        let end = field.index(r.upperBound, offsetBy: radius, limitedBy: field.endIndex) ?? field.endIndex
        return String(field[start..<end])
    }

    private func record(_ r: Session.Result, context: ContextSnapshot, totalMs: Double, outcome: Inserter.Outcome) {
        if outcome.method == .clipboardOnly { pill.flash("Couldn't paste here. Press ⌘V", seconds: 2.5) }
        // No edit capture in terminals at all.
        let learn = !Self.terminals.contains(context.bundleId)
        Task {
            var rec = DictationRecord()
            rec.context = context
            rec.durationS = r.durationS
            rec.chunks = r.chunks
            rec.asrText = r.raw
            rec.cleanedText = r.cleaned
            rec.cleanupPaths = r.paths
            rec.insertMethod = outcome.method.rawValue
            rec.insertConfirmed = outcome.confirmed
            rec.latencyTotalMs = totalMs
            rec.latencyAsrFinalMs = r.asrFinalMs
            rec.latencyCleanupFinalMs = r.cleanFinalMs
            rec.cleanupOrigin = await cleaner.origin
            rec.vocab = r.vocab.joined(separator: "; ")
            if learn { rec.fieldAfter = Self.around(outcome.fieldAfter, r.cleaned) }
            let id = await store.save(rec)
            NotificationCenter.default.post(name: .historyChanged, object: nil)
            if learn, let field = outcome.field, let after = outcome.fieldAfter {
                watchEdits(field, row: id, inserted: r.cleaned, after: after)
            }
        }
    }

    /// Learning from edits (see EditLearner.watch): corrected names go into the dictionary as soon as they're
    /// finished and the bar says so; the edited text is saved once the edit settles or the field is sent.
    private func watchEdits(_ field: AXUIElement, row: Int64, inserted: String, after: String) {
        Task { @MainActor in
            let result = await EditLearner.watch(field, inserted: inserted, after: after) { terms in
                EditLearner.addToDictionary(terms)
                let list = terms.map { "“\($0)”" }.joined(separator: ", ")
                self.pill.flash("Added \(list) to dictionary", seconds: 2.5)
            }
            guard let (later, span) = result else { return }
            await store.setText(row, "field_later", Self.around(later, span))
            await store.setText(row, "edited_text", span)
        }
    }

    // MARK: Permissions and windows

    private func refreshPermissions() {
        permissions.refresh(listening: hotkey.isListening)
    }

    private func startHotkey() {
        // Creating the event tap without Input Monitoring makes macOS pop its permission prompt, so don't try until
        // it's granted: the prompt should only appear when the user clicks that step in setup.
        if !CGPreflightListenEventAccess() || !hotkey.start() {
            // Input Monitoring not granted yet: retry quietly until it is.
            Task {
                try? await Task.sleep(for: .seconds(2))
                startHotkey()
            }
        }
    }

    private func relaunch() {
        UserDefaults.standard.set(true, forKey: "resumeSetup")
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg) { _, _ in
            Task { @MainActor in NSApp.terminate(nil) }
        }
    }

    @objc private func showSetup() { showSetup(celebrate: false) }

    private func showSetup(celebrate: Bool) {
        if celebrate { UserDefaults.standard.set(true, forKey: "setupCelebrated") }
        windows.show("setup", title: "MurmurBee") {
            SetupView(permissions: permissions, settings: settings, relaunch: { [weak self] in self?.relaunch() },
                      done: { [weak self] in
                          guard let self else { return }
                          // "Finish later" doesn't count as finished: setup returns until everything works.
                          let allSet = self.permissions.allGranted && self.hotkey.isListening
                          self.settings.onboarded = allSet
                          if allSet { UserDefaults.standard.set(true, forKey: "setupCelebrated") }
                          self.windows.close("setup")
                          // First time through, the tour comes next; it opens the main window when it ends.
                          if allSet && !UserDefaults.standard.bool(forKey: "tourShown") { self.showTour() }
                          else if allSet { self.showHub(.history) }
                      },
                      celebrateOnAppear: celebrate)
        }
    }

    @objc private func showTour() {
        tour.reset()
        windows.show("tour", title: "Welcome to MurmurBee") {
            TourView(settings: settings, tour: tour,
                     edge: Binding(get: { [settings] in settings.barEdge }, set: { [settings] in settings.barEdge = $0 })) { [weak self] in
                guard let self else { return }
                UserDefaults.standard.set(true, forKey: "tourShown")
                self.windows.close("tour")
                self.showHub(.history)
            }
        }
    }

    @objc private func showSettings() { showHub(.settings) }
    @objc private func openHub() { showHub(.history) }
    @objc private func toggleMeeting() {
        let meetings = MeetingController.shared
        if meetings.phase == .recording { meetings.stop() } else { meetings.startRecording() }
    }

    private func showHub(_ pane: HubModel.Pane) {
        hub.show(pane)
        windows.show("hub", title: "MurmurBee", resizable: true) {
            HubView(model: hub, store: store, settings: settings, permissions: permissions,
                    deleteHistory: { [weak self] in
                        guard let self else { return }
                        Task {
                            await self.store.deleteAll()
                            self.recent.removeAll()
                            self.rebuildMenu()
                            NotificationCenter.default.post(name: .historyChanged, object: nil)
                        }
                    })
        }
    }

    /// The app's menu bar while a window is active: standard app, edit and window menus.
    private func mainMenu() -> NSMenu {
        let main = NSMenu()
        func submenu(_ title: String, _ items: [NSMenuItem]) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            item.submenu = m
            main.addItem(item)
        }
        func item(_ title: String, _ action: Selector?, _ key: String = "", target: AnyObject? = nil,
                  mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            i.target = target
            return i
        }
        submenu("MurmurBee", [
            item("About MurmurBee", #selector(NSApplication.orderFrontStandardAboutPanel(_:))),
            item("Check for Updates…", #selector(SPUStandardUpdaterController.checkForUpdates(_:)), target: updater),
            .separator(),
            item("Settings…", #selector(showSettings), ",", target: self),
            item("Set Up MurmurBee…", #selector(showSetup as () -> Void), target: self),
            item("Take the Tour…", #selector(showTour), target: self),
            .separator(),
            item("Hide MurmurBee", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", mods: [.command, .option]),
            .separator(),
            item("Quit MurmurBee", #selector(NSApplication.terminate(_:)), "q"),
        ])
        submenu("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", mods: [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ])
        submenu("Window", [
            item("History", #selector(openHub), "1", target: self),
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Close", #selector(NSWindow.performClose(_:)), "w"),
        ])
        return main
    }

    // MARK: Menu

    private func rebuildMenu() {
        let menu = NSMenu()
        menu.addItem(withTitle: status, action: nil, keyEquivalent: "")
        let missing = permissionLines().filter { !$0.1 }
        if missing.isEmpty {
            menu.addItem(withTitle: "Hold \(settings.holdKey.rawValue) to talk", action: nil, keyEquivalent: "")
        } else {
            for (name, _) in missing { menu.addItem(withTitle: "✗  \(name) needed", action: nil, keyEquivalent: "") }
            add(menu, "Finish Setup…", #selector(showSetup as () -> Void))
        }
        if let last = recent.first {
            menu.addItem(withTitle: String(format: "Last: %.0f ms from release to paste", last.ms),
                         action: nil, keyEquivalent: "")
        }
        menu.addItem(.separator())

        let paste = add(menu, "Paste Last Dictation", #selector(pasteLast))
        paste.isEnabled = !recent.isEmpty
        let cleanup = add(menu, "Clean Up with AI", #selector(toggleCleanup))
        cleanup.state = settings.cleanupOn ? .on : .off

        if !recent.isEmpty {
            let sub = NSMenu()
            for (i, r) in recent.enumerated() {
                let title = r.text.count > 70 ? String(r.text.prefix(70)) + "…" : r.text
                let item = NSMenuItem(title: title.replacingOccurrences(of: "\n", with: " "),
                                      action: #selector(copyRecent(_:)), keyEquivalent: "")
                item.target = self
                item.tag = i
                sub.addItem(item)
            }
            let recentItem = NSMenuItem(title: "Recent (click to copy)", action: nil, keyEquivalent: "")
            recentItem.submenu = sub
            menu.addItem(recentItem)
        }

        menu.addItem(.separator())
        add(menu, MeetingController.shared.phase == .recording ? "Stop Meeting Notes" : "Start Meeting Notes", #selector(toggleMeeting))
        add(menu, "Open MurmurBee", #selector(openHub))
        add(menu, "Set Up MurmurBee…", #selector(showSetup as () -> Void))
        add(menu, "Take the Tour…", #selector(showTour))
        let s = add(menu, "Settings…", #selector(showSettings))
        s.keyEquivalent = ","
        let u = NSMenuItem(title: "Check for Updates…", action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                           keyEquivalent: "")
        u.target = updater
        menu.addItem(u)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit MurmurBee", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.delegate = self
        statusItem.menu = menu
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    private func permissionLines() -> [(String, Bool)] {
        [("Microphone", permissions.microphone), ("Accessibility", permissions.accessibility),
         ("Input Monitoring", permissions.inputMonitoring && permissions.listening)]
    }

    func menuWillOpen(_ menu: NSMenu) {
        refreshPermissions()
    }

    @objc private func toggleCleanup() {
        settings.cleanupOn.toggle()
        rebuildMenu()
    }

    @objc private func pasteLast() {
        guard let text = recent.first?.text else { return }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))  // let the menu close and focus return
            inserter.insert(text) { [weak self] outcome in
                if outcome.method == .clipboardOnly { self?.pill.flash("Couldn't paste here. Press ⌘V") }
            }
        }
    }

    @objc private func copyRecent(_ sender: NSMenuItem) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(recent[sender.tag].text, forType: .string)
    }
}
